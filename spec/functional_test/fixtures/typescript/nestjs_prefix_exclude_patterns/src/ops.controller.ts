import { Controller, Get } from '@nestjs/common';

@Controller()
export class OpsController {
  @Get('ping')
  ping() {}

  @Get('deep/ping')
  deep() {}
}
