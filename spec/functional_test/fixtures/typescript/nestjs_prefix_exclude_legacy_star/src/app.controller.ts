import { Controller, Get, Post } from '@nestjs/common';

@Controller('old')
export class OldController {
  @Get()
  root() {}

  @Get('x')
  x() {}

  @Get(':y/z')
  deep() {}

  // The one route whose text is `old/*`.
  @Get('*')
  star() {}
}

@Controller('mid')
export class MidController {
  @Get(':q/end')
  end() {}
}

@Controller()
export class AppController {
  @Post('auth/login')
  login() {}

  @Get('trail/:y')
  trail() {}

  @Get('legacy/one/two')
  legacy() {}

  @Get('invites/:code')
  accept() {}

  @Get('files/:name.json')
  file() {}

  @Get('files/:name.xml')
  otherFile() {}

  @Get('docs')
  docs() {}

  @Get('docs/json')
  docsJson() {}

  @Get('health')
  health() {}

  @Get('health/live')
  live() {}

  @Get('health/live/deep')
  deepHealth() {}

  @Get('pair/one-two')
  pair() {}

  @Get('pair/one')
  single() {}
}
