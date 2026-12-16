---
name: new-feature
description: Scaffold a new DailyRound feature (folders, REST route handlers, caching, i18n, tests) following AGENTS.md and the Next 16 Cache Components model
---

# New Feature Scaffold — DailyRound

AGENTS.md is the source of truth for stack, conventions, design, a11y and the "Do NOT" list. This skill only adds the **scaffold recipe**. If the two ever disagree, AGENTS.md wins — then fix this file.

Before writing Next.js code, check the relevant guide in `node_modules/next/dist/docs/`.

## 1. File structure (new modules = REST, not Server Actions)

```
src/app/api/{name}/**/route.ts   thin adapter: auth() -> Zod validate -> call domain -> respond
src/features/{name}/
  domain/      business logic, no HTTP / Next / Supabase imports
  data.ts      Supabase access, called by domain/ and by Server Components
  services/    client-side fetch, responses parsed with Zod
  hooks/       TanStack Query useQuery / useMutation
  components/
  types.ts     derived from Tables<'...'> in @/lib/types/database
src/app/[locale]/(app)/{name}/page.tsx   (app) group = QueryClientProvider + auth
src/__tests__/features/{name}/   mirrors src/
messages/fr.json + messages/en.json   one namespace per feature
supabase/migrations/              if DB changes (RLS on every table), then regenerate types:
                                  npx supabase gen types typescript --local > src/lib/types/database.ts
```

Server Actions only if a form must work without JavaScript.

## 2. Rendering and caching (cacheComponents: true)

| Data | How |
|---|---|
| Per-user / session | `auth()` / `cookies()` inside `<Suspense>`, never cached |
| Shared, has a shelf life | `'use cache'` + `cacheLife('minutes'|'hours'|...)` + `cacheTag('{domain}:{scope}')` |
| Changes only on deploy | plain JSX, or `'use cache'` + `cacheLife('max')` + `cacheTag` — never `'max'` for DB-backed data |

- User-scoped cached data: pass `userId` as an **argument** (part of the cache key).
- `Math.random` / `Date.now` / `crypto.randomUUID`: inside `<Suspense>`, a `'use cache'` scope, or after `await connection()` — otherwise the build fails.
- Private authenticated responses are never CDN-cached, even on GET.
- Never export `dynamic`, `revalidate`, `fetchCache`, `runtime`. Never use `unstable_cache`.
- After a write in a route handler: `revalidateTag('{domain}:{userId}', { expire: 0 })`.
- `revalidateTag` always takes a 2nd argument (`'max'` or `{ expire: 0 }`). `updateTag` is Server-Action-only.

## 3. Client data pattern

```ts
const mutation = useMutation({
  mutationFn: service.update,
  onMutate: async (input) => { /* cancelQueries, snapshot, optimistic set */ },
  onError: (_err, _input, ctx) => { /* rollback from ctx */ },
  onSettled: () => queryClient.invalidateQueries({ queryKey: ['{name}'] }),
})
```

No `useEffect` + `fetch`, no `useOptimistic` / `useActionState` with TanStack Query.

## 4. Checklist before saying "done"

- [ ] `auth()` re-checked in **every** route handler
- [ ] Zod on input (handler) and on response (service); no `as T`, no `any`
- [ ] All strings in fr.json + en.json
- [ ] Tests for domain/ pure functions and critical hooks
- [ ] 5 axes checked: security, perf, a11y (56px targets, 7:1 contrast, keyboard), SEO, caching
- [ ] `npm run lint && npm run typecheck && npm run test`
