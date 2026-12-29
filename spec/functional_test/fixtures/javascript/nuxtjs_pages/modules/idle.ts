import { defineNuxtModule, extendPages } from '@nuxt/kit'

function never () {
  extendPages((pages) => { pages.push({ name: 'never', path: '/never', file: '~~/runtime/view.vue' }) })
}

export default defineNuxtModule({
  setup () {
    const later = () => extendPages((pages) => { pages.push({ name: 'later', path: '/later', file: '~~/runtime/view.vue' }) })
    later()
    if (false) {
      extendPages((pages) => { pages.push({ name: 'dead', path: '/dead', file: '~~/runtime/view.vue' }) })
    }
  }
})
