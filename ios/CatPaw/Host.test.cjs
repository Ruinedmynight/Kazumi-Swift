const { test } = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const { createHash } = require('node:crypto')
const { spawn } = require('node:child_process')
const { once } = require('node:events')
const { setTimeout: sleep } = require('node:timers/promises')
const { roads, media } = require('./Host.cjs')

test('routes keep opaque IDs and empty lanes aligned', () => {
  const result = roads({vod_play_from: 'a$$$b', vod_play_url: '$$$一$abc$def#二$xyz'})
  assert.deepEqual(result[0].identifier, ['一', '二'])
  assert.deepEqual(JSON.parse(result[0].data[0]), {flag: 'b', id: 'abc$def'})
  assert.deepEqual(roads(null), [])
})

test('reject invalid media and malformed headers', () => {
  assert.throws(() => media({url: 'file:///private'}, 1))
  assert.throws(() => media({url: 'https://example.org', parse: 1}, 1))
  assert.deepEqual(media({url: '/test', header: {Cookie: 'a\r\nb', Host: 'x'}}, 123),
    {url: 'http://127.0.0.1:123/test', headers: {}})
})

test('two local CommonJS sources, search, selection, expiring URLs, stop and restart', async t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'kazumi-cat-'))
  const ready = path.join(root, 'port')
  const token = 'only-for-local-fixture'
  const alias = path.join(root, 'alias')
  fs.symlinkSync(root, alias, process.platform === 'win32' ? 'junction' : 'dir')
  const args = [require.resolve('./Host.cjs'), alias, token, ready]
  if (process.env.CATPAW_TEST_JITLESS) args.unshift('--jitless')
  const proc = spawn(process.env.CATPAW_TEST_NODE || process.execPath, args, {stdio: 'inherit'})
  t.after(async () => {
    if (proc.exitCode === null && !proc.signalCode) {
      const exit = once(proc, 'exit')
      proc.kill()
      await exit
    }
    fs.rmSync(root, {recursive: true, force: true})
  })
  for (let i = 0; i < 800 && !fs.existsSync(ready); i++) await sleep(25)
  const url = 'http://127.0.0.1:' + fs.readFileSync(ready, 'utf8')
  function install(name, script = '//' + name + '\n' + fixture) {
    const id = createHash('sha256').update(script).digest('hex')
    const dir = path.join(root, id)
    fs.mkdirSync(dir)
    fs.writeFileSync(path.join(dir, 'index.js'), script)
    fs.writeFileSync(path.join(dir, 'settings.json'), JSON.stringify({name}))
    return id
  }
  async function call(id, action, value) {
    const res = await fetch(url, {method: 'POST', headers: {'x-kazumi-key': token},
      body: JSON.stringify({id, action, site: 'a', value})})
    if (!res.ok) throw Error(await res.text())
    return res.json()
  }
  assert.equal((await fetch(url, {method: 'POST'})).status, 403)
  const broken = install('missing', "require('kazumi-unavailable-fixture')")
  await assert.rejects(call(broken, 'sites'), /缺少依赖 kazumi-unavailable-fixture/)
  await assert.rejects(call(install('html', '<html>Not a script</html>'), 'sites'), /网页/)
  await assert.rejects(call(install('empty', 'module.exports = {}'), 'sites'), /未找到 start/)
  const bad = install('async', "exports.start = () => setImmediate(() => { throw Error('private-token') })")
  await assert.rejects(call(bad, 'sites'), error => error.message.includes('脚本运行失败') && !error.message.includes('private-token'))
  // Touch the lazy globals at module load, then exercise real HTTP from the worker.
  const network = install('network', `
    const headers = new Headers({ 'content-type': 'application/json' })
    const form = new FormData()
    form.append('key', 'value')
    exports.start = () => {
      const server = catServerFactory(async (req, res) => {
        if (req.url === '/probe') return res.end(JSON.stringify({name: form.get('key')}))
        const request = new Request('http://127.0.0.1:' + server.address().port + '/probe', {headers})
        const response = await fetch(request)
        if (!(response instanceof Response)) throw Error('Response mismatch')
        const {name} = await response.json()
        res.end(JSON.stringify({video:{sites:[{type:3, name, api:'/spider/probe/3'}]}}))
      })
      server.listen(0, '127.0.0.1')
    }
  `)
  assert.equal((await call(network, 'sites'))[0].name, 'value')
  await call(network, 'stop')
  const a = install('A'), b = install('B')
  const [sites, other] = await Promise.all([call(a, 'sites'), call(b, 'sites')])
  assert.equal(sites.length, 1)
  assert.deepEqual(sites, other)
  const web = (await call(a, 'website')).url
  assert.equal(new URL(web).hostname, '127.0.0.1')
  assert.notEqual(new URL(web).port, new URL((await call(b, 'website')).url).port)
  assert.equal(await (await fetch(web)).text(), 'A')
  assert.equal((await fetch(new URL('/config', web))).status, 403)
  const [hit] = await call(a, 'search', '示例')
  assert.deepEqual(hit, {name: '示例A', src: '42'})
  const [road] = await call(a, 'detail', hit.src)
  assert.equal(road.name, '高清')
  const play = await call(a, 'play', road.data[0])
  assert.equal(play.url, 'https://example.org/A/1')
  assert.equal(play.headers.cookie, 'a=A')
  assert.equal((await call(a, 'play', road.data[0])).url, 'https://example.org/A/2')
  await call(a, 'stop')
  assert.equal((await call(b, 'search', '示例'))[0].name, '示例B')
  assert.equal((await call(a, 'search', '示例'))[0].name, '示例A')
  await call(a, 'stop')
  fs.writeFileSync(path.join(root, a, 'index.js'), 'changed')
  await assert.rejects(call(a, 'sites'), /脚本已改变/)
})

// Fixture follows the CatPawOpen start(config) and catServerFactory contract.
const fixture = `
const assert = require('node:assert/strict')
const path = require('node:path')
let server
exports.start = ({name}) => {
  assert.equal(path.resolve(process.env.NODE_PATH), __dirname)
  let count = 0, initialized = false
  server = catServerFactory(async (req, res) => {
    let raw = ''
    for await (const chunk of req) raw += chunk
    const body = JSON.parse(raw || '{}')
    const send = obj => res.end(JSON.stringify(obj))
    switch (req.url) {
      case '/config': return send({video:{sites:[
        {type:3,name:'同名',key:'a',api:'/spider/a/3'}, {type:4,name:'推送',api:'/push'}
      ]}})
      case '/website': return res.end(name)
      case '/spider/a/3/init': initialized = true; return res.end()
      case '/spider/a/3/search':
        assert.equal(initialized, true)
        assert.equal(body.page, 1)
        return send({list:[{vod_id:42,vod_name:body.wd + name}]})
      case '/spider/a/3/detail':
        assert.equal(body.id, '42')
        return send({list:[{vod_play_from:'高清',vod_play_url:'第一集$token'}]})
      case '/spider/a/3/play':
        assert.deepEqual(body, {flag:'高清',id:'token'})
        return send({url:['原画','https://example.org/' + name + '/' + (++count)],header:{Cookie:'a=' + name}})
      default: return res.writeHead(404).end()
    }
  })
  // Some wrappers rely on HOST/DEV_HTTP_PORT and default to a public listener.
  const port = Number(process.env.DEV_HTTP_PORT || process.env.PORT || 9988)
  server.listen({port, host: process.env.HOST || '0.0.0.0'})
}
exports.stop = () => server.close()
`
