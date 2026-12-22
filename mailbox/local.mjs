// Runs the mailbox on this computer for testing: node local.mjs [port]
import { createServer } from 'node:http'
import { readFileSync } from 'node:fs'
import { DatabaseSync } from 'node:sqlite'
import worker from './src/index.js'

const db = new DatabaseSync(':memory:')
db.exec(readFileSync(new URL('./schema.sql', import.meta.url), 'utf8'))
const plain = v => (v instanceof ArrayBuffer ? new Uint8Array(v) : v)
const DB = {
  prepare: sql => ({
    bind: (...args) => ({
      run: async () => db.prepare(sql).run(...args.map(plain)),
      first: async () => db.prepare(sql).get(...args.map(plain)) ?? null,
    }),
  }),
}
createServer(async (req, res) => {
  const chunks = []
  for await (const c of req) chunks.push(c)
  const body = Buffer.concat(chunks)
  const answer = await worker.fetch(new Request(`http://127.0.0.1${req.url}`, {
    method: req.method, headers: req.headers, body: body.length ? body : undefined,
  }), { DB })
  res.writeHead(answer.status, Object.fromEntries(answer.headers))
  res.end(Buffer.from(await answer.arrayBuffer()))
}).listen(Number(process.argv[2] ?? 48750), '127.0.0.1', () => console.log('ready'))
