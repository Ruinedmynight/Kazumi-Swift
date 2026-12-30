'use strict'
const http = require('node:http')
const fs = require('node:fs')
const path = require('node:path')
const { Worker, isMainThread, parentPort, workerData } = require('node:worker_threads')
const { createHash } = require('node:crypto')
const host = '127.0.0.1'

// Only surface known diagnostics. Errors from scripts can contain private URLs and credentials.
function startupError(error, phase) {
  const code = error?.code
  const message = String(error?.message || '')
  let detail
  if (code === 'MODULE_NOT_FOUND' || code === 'ERR_MODULE_NOT_FOUND') {
    const name = message.match(/Cannot find (?:module|package) ['"]((?:@[\w.-]+\/)?[\w.-]+)['"]/i)?.[1]
    detail = name ? '缺少依赖 ' + name : '缺少依赖文件，请使用打包完整的脚本'
  } else if (code === 'EACCES' || code === 'EPERM' || code === 'EROFS') {
    detail = '脚本无法访问目录，请检查数据目录设置'
  } else if (code === 'EADDRINUSE') {
    detail = '监听端口已被占用'
  } else if (code === 'ERR_REQUIRE_ESM') {
    detail = '脚本需要 ES 模块支持'
  } else if (code === 'NO_START') {
    detail = '未找到 start(config) 入口'
  } else if (code === 'NOT_JS') {
    detail = '下载到的是网页，请使用 JS 文件直链'
  } else if (error instanceof SyntaxError || error?.name === 'SyntaxError') {
    detail = '文件格式或语法错误'
  } else if (error?.name === 'ReferenceError' && /^[a-z_$][\w$]{0,48} is not defined$/i.test(message)) {
    detail = '缺少运行环境变量 ' + message.split(' ')[0]
  } else {
    detail = /^(?:ERR_[A-Z_]+|E[A-Z]{2,18})$/.test(code) ? code :
      ['ReferenceError','TypeError','RangeError'].includes(error?.name) ? error.name : '运行环境异常'
  }
  return '脚本' + phase + '失败：' + detail
}

let phase = '初始化'
async function runSource() {
  const { dir, secret } = workerData
  // Node 18 lazily initializes Undici even on a read of Headers. Its HTTP
  // parser requires Wasm, which NodeMobile on iOS does not provide.
  if (typeof WebAssembly === 'undefined') {
    phase = '初始化网络接口'
    const keys = ['fetch', 'Headers', 'FormData', 'Request', 'Response']
    for (const key of keys) delete globalThis[key]
    const impl = require('./CatFetch.cjs')
    for (const key of keys) {
      Object.defineProperty(globalThis, key, {
        value: key === 'fetch' ? impl.default : impl[key], configurable: true, writable: true
      })
    }
    phase = '初始化'
  }
  process.env.NODE_PATH = dir
  process.env.NODE_ENV = 'development'
  // Use each Worker's private environment. "0" lets the OS allocate a free port.
  process.env.HOST = host
  process.env.DEV_HTTP_PORT = '0'
  process.env.PORT = '0'
  process.env.CATPAW_CACHE_DIR = dir
  process.env.CATVOD_DISABLE_AUTOSTART = '1'
  globalThis.catDartServerPort = () => 0
  globalThis.catServerFactory = handle => {
    const server = http.createServer((req, res) => {
      const origin = 'http://' + host + ':' + server.address().port
      if (req.headers.host !== origin.slice(7) ||
          (req.headers.origin && req.headers.origin !== origin) ||
          (req.headers['sec-fetch-site'] === 'cross-site' && req.method !== 'GET')) {
        res.writeHead(403).end()
        return
      }
      if (req.headers['x-kazumi-key'] !== secret &&
          /^\/(?:config|spider\/.*\/(?:init|search|detail|play))\/?(?:\?|$)/.test(req.url)) {
        res.writeHead(403).end()
        return
      }
      delete req.headers['x-kazumi-key']
      handle(req, res)
    })
    server.once('listening', () => {
      if (server.address().address !== host) throw Error('仅支持本机监听')
      parentPort.postMessage(server.address().port)
    })
    return server
  }
  phase = '读取配置'
  const settings = JSON.parse(fs.readFileSync(path.join(dir, 'settings.json'), 'utf8'))
  phase = '加载'
  const mod = require(path.join(dir, 'index.js'))
  const api = mod?.start ? mod : mod?.default
  if (typeof api?.start !== 'function') throw Object.assign(Error(), {code: 'NO_START'})
  phase = '启动'
  parentPort.once('message', async () => {
    try { await api.stop?.() } finally { process.exit(0) }
  })
  await api.start(settings)
}

async function read(stream, limit) {
  const chunks = []
  let size = 0
  for await (const chunk of stream) {
    if ((size += chunk.length) > limit) throw Error('响应过大')
    chunks.push(chunk)
  }
  return Buffer.concat(chunks).toString('utf8')
}

function request(port, secret, route, body) {
  return new Promise((resolve, reject) => {
    const req = http.request({host, port, path: route, method: body ? 'POST' : 'GET',
      headers: {'X-Kazumi-Key': secret, 'Content-Type': 'application/json'}, agent: false}, async res => {
      try {
        const raw = await read(res, 12 << 20)
        if (res.statusCode < 200 || res.statusCode >= 300) throw Error('猫爪接口 HTTP ' + res.statusCode)
        resolve(route.endsWith('/init') ? {} : JSON.parse(raw))
      } catch (e) { reject(e) }
    })
    req.on('error', reject)
    req.setTimeout(18000, () => req.destroy(Error('猫爪接口超时')))
    req.end(body ? JSON.stringify(body) : undefined)
  })
}

function roads(item) {
  const flags = String(item?.vod_play_from ?? '').split('$$$')
  return String(item?.vod_play_url ?? '').split('$$$').map((group, i) => {
    const flag = flags[i] || ''
    const road = {name: flag || '线路 ' + (i + 1), data: [], identifier: []}
    for (const part of group.split('#')) {
      const sep = part.indexOf('$')
      const id = part.slice(sep + 1).trim()
      if (!id) continue
      const label = sep > 0 ? part.slice(0, sep) : '第 ' + (road.data.length + 1) + ' 集'
      road.identifier.push(label)
      road.data.push(JSON.stringify({id, flag}))
    }
    return road
  }).filter(r => r.data.length)
}

function media(result, port) {
  const urls = Array.isArray(result.url) ? result.url : [result.url]
  const raw = urls.find(x => typeof x === 'string' && /^(?:https?:\/\/|\/(?!\/))/.test(x))
  if (!raw || Number(result.parse) === 1) throw Error('源没有返回可直播放的视频地址')
  const url = new URL(raw, 'http://' + host + ':' + port)
  if (url.username || url.password) throw Error('无效播放地址')
  const headers = {}
  for (const [key, value] of Object.entries(result.header || result.headers || {})) {
    const name = key.toLowerCase()
    if (['user-agent', 'referer', 'cookie'].includes(name) &&
        typeof value === 'string' && !/[\0\r\n]/.test(value)) headers[name] = value
  }
  return {url: url.href, headers}
}

function serve(root, secret, ready) {
  const sources = new Map()
  function start(id) {
    if (sources.has(id)) return sources.get(id)
    const dir = fs.realpathSync(path.join(root, id))
    const code = fs.readFileSync(path.join(dir, 'index.js'))
    if (createHash('sha256').update(code).digest('hex') !== id) throw Error('脚本已改变，请重新添加')
    if (/^\s*<(?:!doctype|html|head|body)\b/i.test(code.subarray(0, 512).toString())) {
      throw Error(startupError({code: 'NOT_JS'}, '加载'))
    }
    const worker = new Worker(__filename, {workerData: {dir, secret}, argv: [], stdout: true, stderr: true})
    worker.stdout.resume()
    worker.stderr.resume()
    const entry = {worker, init: new Map()}
    sources.set(id, entry)
    entry.ready = new Promise((resolve, reject) => {
      const timeout = setTimeout(() => {
        reject(Error('猫爪源启动超时，请检查网络后重试'))
        worker.terminate()
      }, 75000)
      const fail = message => {
        clearTimeout(timeout)
        reject(Error(message))
        worker.terminate()
      }
      worker.once('error', error => fail(startupError(error, '运行')))
      worker.once('exit', () => {
        clearTimeout(timeout)
        if (sources.get(id) === entry) sources.delete(id)
        reject(Error('脚本已退出'))
      })
      worker.once('message', port => {
        clearTimeout(timeout)
        if (port?.failure) return fail(port.failure)
        if (!Number.isInteger(port) || port < 1 || port > 65535) return fail('脚本返回的监听端口无效')
        resolve(port)
      })
    })
    return entry
  }
  async function dispatch({id, action, site, value}) {
    if (!/^[a-f0-9]{64}$/.test(id)) throw Error('无效源')
    if (action === 'stop') {
      const entry = sources.get(id)
      if (entry) {
        entry.worker.postMessage('stop')
        await new Promise(resolve => {
          const timer = setTimeout(() => entry.worker.terminate(), 600)
          entry.worker.once('exit', () => { clearTimeout(timer); resolve() })
        })
      }
      return {}
    }
    const entry = start(id)
    const port = await entry.ready
    if (action === 'website') {
      // Site availability may change while editing the source's own configuration.
      entry.sites = null
      entry.init.clear()
      return {url: 'http://' + host + ':' + port + '/website'}
    }
    if (!entry.sites || action === 'sites') {
      const config = await request(port, secret, '/config')
      const sites = new Map()
      for (const s of config.video?.sites || []) {
        if (Number(s.type) !== 3 || Number(s.indexs) === 1 || Number(s.searchable) === 0) continue
        if (!s.name || !/^\/[\w./%-]+$/.test(s.api) || s.api.includes('..')) continue
        const key = String(s.key || s.api)
        sites.set(key, {key, name: String(s.name), api: s.api.replace(/\/+$/, '')})
      }
      entry.sites = sites
    }
    if (action === 'sites') return [...entry.sites.values()]
    const s = entry.sites.get(site)
    if (!s) throw Error('站点已移除，请重新读取源')
    const call = (method, body) => request(port, secret, s.api + '/' + method, body)
    if (!entry.init.has(site)) {
      entry.init.set(site, call('init', {}).catch(error => { entry.init.delete(site); throw error }))
    }
    await entry.init.get(site)
    if (action === 'search') {
      const data = await call('search', {wd: value, page: 1})
      return (data.list || []).filter(v => v.vod_name && v.vod_id != null)
        .map(v => ({name: String(v.vod_name), src: String(v.vod_id)}))
    }
    if (action === 'detail') return roads((await call('detail', {id: value})).list?.[0])
    if (action === 'play') {
      const episode = JSON.parse(value)
      return media(await call('play', {id: episode.id, flag: episode.flag}), port)
    }
    throw Error('未知操作')
  }
  const control = http.createServer(async (req, res) => {
    if (req.method !== 'POST' || req.url !== '/' || req.headers['x-kazumi-key'] !== secret) {
      res.writeHead(403).end()
      return
    }
    try {
      const result = await dispatch(JSON.parse(await read(req, 1 << 20)))
      res.end(JSON.stringify(result))
    } catch (error) {
      const safe = /^(猫爪|脚本|源没有|站点已)/.test(error.message)
      res.writeHead(422).end(safe ? error.message : '猫爪源返回数据异常')
    }
  })
  control.listen(0, host, () => fs.writeFileSync(ready, String(control.address().port)))
}

if (!isMainThread) runSource().catch(error => {
  parentPort.postMessage({failure: startupError(error, phase)})
  parentPort.close()
})
else if (require.main === module) serve(...process.argv.slice(2))
module.exports = {roads, media}
