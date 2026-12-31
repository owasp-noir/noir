import { Elysia } from 'elysia'
import { packaged } from '@demo/parents'

// The package name is not resolved, so `packaged` may be below this prefix.
new Elysia({ prefix: '/workspace' }).use(packaged).listen(3006)
