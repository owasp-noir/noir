import { createResolver, defineNuxtModule, extendPages as addPages } from '@nuxt/kit'

const base = '/shop'

export default defineNuxtModule({
  setup () {
    const { resolve } = createResolver(import.meta.url)
    addPages((routes) => {
      routes.push(
        { name: 'shop', path: base, file: resolve('../../runtime/view.vue'), children: [
          { name: 'shop-cart', path: 'cart', file: resolve('../../runtime/view.vue') },
          { name: 'shop-item', path: 'item/:sku', file: resolve('../../runtime/view.vue') }
        ] },
        { name: 'shop-help', path: `${base}-help`, file: resolve('../../runtime/view.vue') }
      )
    })
    addPages((pages) => {
      pages.push({ name: 'second', path: '/second-call', file: resolve('../../runtime/view.vue') })
    })
  }
})
