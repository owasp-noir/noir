import { createResolver, defineNuxtModule, extendPages } from '@nuxt/kit'

export default defineNuxtModule({
  setup () {
    const { resolve } = createResolver(import.meta.url)
    const file = resolve('../runtime/moved.vue')
    const view = resolve('../runtime/shown.vue')
    extendPages((pages) => {
      pages.unshift({ name: 'preview', path: '/preview', file: resolve('../runtime/view.vue') })
      pages.push({ name: 'campaign', path: '/campaign/:code', file: resolve('../runtime/view.vue') })
      pages.push({ name: 'pushed', path: '/pushed', file: resolve('../runtime/moved.vue') })
      pages.push({ name: 'pushed-short', path: '/pushed-short', file })
      pages.push({ name: 'pushed-view', path: '/pushed-view', file: view })
    })
  }
})
