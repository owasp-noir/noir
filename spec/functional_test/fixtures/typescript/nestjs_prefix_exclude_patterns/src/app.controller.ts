import { All, Controller, Get, Post, VERSION_NEUTRAL } from '@nestjs/common';

@Controller()
export class AppController {
  @Post('auth/login')
  login() {}

  @Get('auth/oauth/callback')
  callback() {}

  // Without the slash `auth/{*path}` needs, and a sibling sharing its text.
  @Get('auth')
  auth() {}

  @Get('authors')
  authors() {}

  @Get('shared/:id')
  shared() {}

  @Get('bundle')
  bundle() {}

  @Get('bundle/a/b')
  bundled() {}

  @Get('invites/:code')
  accept() {}

  @Post('invites/bulk')
  bulk() {}

  @Get('invites/:code/items')
  items() {}

  @Post('hooks/stripe/events')
  stripe() {}

  @Get('hooks/status')
  hookStatus() {}

  @Get('tenants/:tenantId/public')
  tenantPublic() {}

  @Get('tenants/:tenantId/private')
  tenantPrivate() {}

  @Get('callbacks/github')
  github() {}

  @Get('legacy/one/two')
  legacy() {}

  @Get('old/thing')
  old() {}

  @Get('mid/:x/end')
  mid() {}

  @Get('plus/one')
  plus() {}

  @Get('status/:part')
  status() {}

  @Get('trail/:y')
  trail() {}

  @All('echo')
  echo() {}

  @All('relay/:to')
  relay() {}

  @Get('lists/:id')
  list() {}

  @Get('quoted/:id')
  quoted() {}

  @Get('numeric/one')
  numeric() {}

  @Get(`${process.env.SEGMENT}/partial`)
  partial() {}

  @Get('regex/:id')
  regex() {}
}

@Controller('assets')
export class AssetsController {
  @Get()
  root() {}

  @Get('img/:name')
  image() {}
}

@Controller('pages')
export class PagesController {
  @Get()
  index() {}

  @Get(':name')
  page() {}
}

@Controller('mirror')
export class MirrorController {
  @All('*splat')
  mirror() {}
}

// Nest reads `@Get()` as `/`, so this path is `/session/` to the exclude.
@Controller('session')
export class SessionController {
  @Get()
  show() {}
}

// An empty array element adds no slash.
@Controller('pair')
export class PairController {
  @Get(['', 'two'])
  both() {}
}

@Controller({ path: 'webhooks', version: '1' })
export class WebhooksController {
  @Post(':source')
  receive() {}
}

@Controller({ path: 'vprobe', version: '1' })
export class VersionSegmentController {
  @Get()
  root() {}
}

@Controller({ path: 'vlit', version: '1' })
export class VersionLiteralController {
  @Get()
  root() {}
}

// A `v1` the route spells itself is not its version.
@Controller({ path: 'v1/status/raw', version: VERSION_NEUTRAL })
export class NeutralController {
  @Get()
  raw() {}
}
