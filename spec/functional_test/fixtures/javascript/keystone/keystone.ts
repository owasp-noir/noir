import { config as makeConfig } from '@keystone-6/core'
import { lists } from './schema'

const graphql = { path: '/cms/graphql' }
export default makeConfig({
  db: { provider: 'sqlite', url: 'file:./keystone.db' },
  lists,
  graphql,
  ui: { basePath: '/admin' },
})
