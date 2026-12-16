import { Controller, Get, Req } from '@nestjs/common'

@Controller('users')
export class UsersController {
  @Get(':id')
  find(@Req() req) {
    const example = "req.query.fake + req.headers['x-fake']"
    const template = `req.body.fakeTemplate`
    const pattern = /req\.query\.fakeRegex/
    const label = `user: ${req.query.label}`
    return [example, template, pattern, label, req.query.page,
      req.headers['x-token'], req.body["name"], req.params.id]
  }
}
