// NetPeek + Flux mailbox: holds one locked box per device so the two can sync
// away from home. It never has the key. API: docs/SYNC-PLAN.md.
const MAX_BYTES = 1 << 20
const KEEP_DAYS = 30

const empty = (status, headers) => new Response(null, { status, headers: { 'Cache-Control': 'no-store', ...headers } })

export default {
  async fetch(request, env) {
    const token = /^Bearer ([A-Za-z0-9_-]{43})$/.exec(request.headers.get('Authorization') ?? '')?.[1]
    const route = /^\/v1(?:\/(phone|mac))?$/.exec(new URL(request.url).pathname)
    if (!route) return empty(404)
    if (!token) return empty(401)

    const ip = request.headers.get('CF-Connecting-IP') ?? 'unknown'
    if (env.LIMIT && !(await env.LIMIT.limit({ key: ip })).success) return empty(429, { 'Retry-After': '60' })

    // Only a hash of the token is stored, so the database can't open boxes.
    const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(token))
    const box = [...new Uint8Array(digest)].map(b => b.toString(16).padStart(2, '0')).join('')
    const slot = route[1]

    if (request.method === 'DELETE' && !slot) {
      await env.DB.prepare('DELETE FROM boxes WHERE box = ?').bind(box).run()
      return empty(204)
    }
    if (!slot) return empty(405)

    if (request.method === 'GET') {
      const row = await env.DB.prepare('SELECT body FROM boxes WHERE box = ? AND slot = ?').bind(box, slot).first()
      if (!row) return empty(404)
      return new Response(new Uint8Array(row.body), {
        headers: { 'Content-Type': 'application/octet-stream', 'Cache-Control': 'no-store' },
      })
    }
    if (request.method === 'PUT') {
      if (Number(request.headers.get('Content-Length')) > MAX_BYTES) return empty(413)
      const body = await request.arrayBuffer()
      if (body.byteLength > MAX_BYTES) return empty(413)
      if (body.byteLength < 28) return empty(400)
      await env.DB.prepare('INSERT OR REPLACE INTO boxes (box, slot, body, saved) VALUES (?, ?, ?, ?)')
        .bind(box, slot, body, Date.now()).run()
      return empty(204)
    }
    return empty(405)
  },

  // Once a day: remove boxes nobody has touched for a month.
  async scheduled(_event, env) {
    await env.DB.prepare('DELETE FROM boxes WHERE saved < ?').bind(Date.now() - KEEP_DAYS * 86_400_000).run()
  },
}
