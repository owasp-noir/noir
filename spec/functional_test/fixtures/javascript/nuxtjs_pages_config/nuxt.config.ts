import { fileURLToPath } from 'node:url'

export default defineNuxtConfig({
  srcDir: 'src/',
  dir: { pages: 'views' },
  app: { baseURL: '/store/' },
  routeRules: { '/proxy/**': { proxy: 'https://backend.example/**' } },
  hooks: {
    'pages:extend' (pages) {
      pages.push({ name: 'config-hook', path: '/config-hook/:ref', file: fileURLToPath(new URL('./extra/hook.vue', import.meta.url)) })
    }
  }
})
