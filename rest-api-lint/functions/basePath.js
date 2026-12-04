// 1.1: the URL a path is served at (server URL + path key) starts with /rest/api/{n}.
// Path-level servers override root servers; a server variable takes its default.
// ponytail: operation-level servers are ignored; check them if a service uses them.
export default function basePath(doc) {
  const results = [];
  for (const [key, item] of Object.entries(doc.paths ?? {})) {
    if (!key.startsWith('/')) continue;
    const servers = item?.servers ?? doc.servers ?? [{ url: '/' }];
    for (const server of servers) {
      const url = server.url.replace(/\{([^}]+)\}/g, (m, v) => server.variables?.[v]?.default ?? m);
      const base = new URL(url, 'http://host/').pathname.replace(/\/$/, '');
      if (!/^\/rest\/api\/\d+(\/|$)/.test(base + key)) {
        results.push({ message: `${base + key} is not under /rest/api/{api-version}`, path: ['paths', key] });
        break;
      }
    }
  }
  return results;
}
