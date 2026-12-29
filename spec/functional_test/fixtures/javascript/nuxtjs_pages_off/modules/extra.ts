import { extendPages } from '@nuxt/kit'

export default () => extendPages(pages => pages.push({ path: '/extra', file: '~/view.vue' }))
