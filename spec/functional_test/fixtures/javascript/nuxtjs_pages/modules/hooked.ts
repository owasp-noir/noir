import { createResolver, defineNuxtModule } from '@nuxt/kit'

export default defineNuxtModule({
  setup (_options, nuxt) {
    const { resolve } = createResolver(import.meta.url)
    const pages = []
    pages.push({ name: 'not-a-page', path: '/not-a-page', file: resolve('../runtime/view.vue') })
    nuxt.hook('pages:extend', (pages) => {
      pages.push({ name: 'hooked', path: '/hooked', file: resolve('../runtime/view.vue') })
      for (const code of ['de', 'nl']) {
        pages.push({ name: `region-${code}`, path: `/region/${code}`, file: resolve('../runtime/view.vue') })
      }
    })
  }
})
