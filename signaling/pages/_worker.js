// Cloudflare Pages front for AirMic: serves the phone page and forwards /room/<id> WebSockets
// to the Room Durable Object, which lives in the "airmic" Worker (see ../wrangler.toml).
// The public address is then <project>.pages.dev, which carries no account name.
export default {
  async fetch(req, env) {
    const m = new URL(req.url).pathname.match(/^\/room\/([a-z0-9]{6,32})$/);
    if (m) return env.ROOMS.get(env.ROOMS.idFromName(m[1])).fetch(req);
    return env.ASSETS.fetch(req);
  },
};
