import { extendPages } from 'nuxt/kit'

export default () => {
  extendPages(pages => pages.push({ name: 'unlisted', path: '/unlisted', file: '~~/runtime/view.vue' }))
}
