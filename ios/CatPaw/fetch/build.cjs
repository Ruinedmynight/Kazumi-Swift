'use strict'
const fs = require('node:fs')
const path = require('node:path')
const { buildSync } = require('esbuild')

process.chdir(__dirname)
const licenses = ['node-fetch', 'data-uri-to-buffer', 'fetch-blob', 'formdata-polyfill',
  'node-domexception', 'web-streams-polyfill'].map(name => {
  const dir = path.join('node_modules', name)
  const license = fs.readdirSync(dir).find(f => /^LICENSE(\.md)?$/i.test(f))
  let text = fs.readFileSync(path.join(dir, license || 'README.md'), 'utf8')
  if (!license) {
    if (!text.includes('(The MIT License)')) throw Error('Missing license: ' + name)
    text = text.slice(text.indexOf('(The MIT License)')).split('[rfc]:')[0]
  }
  return name + '\n' + text.trim()
}).join('\n\n')
buildSync({
  absWorkingDir: __dirname, entryPoints: [require.resolve('node-fetch')], bundle: true, format: 'cjs', platform: 'node', target: 'node18',
  outfile: '../CatFetch.cjs', legalComments: 'inline',
  footer: { js: licenses.split(/\r?\n/).map(line => '// ' + line).join('\n') }
})
