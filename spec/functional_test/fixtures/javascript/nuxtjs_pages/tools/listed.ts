import { extendPages } from 'nuxt/kit'

export default () => {
  extendPages(pages => pages.push({ name: 'listed', path: '/listed', file: '~~/runtime/view.vue' }))
}
