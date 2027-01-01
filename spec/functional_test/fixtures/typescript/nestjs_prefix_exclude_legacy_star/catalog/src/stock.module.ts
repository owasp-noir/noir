import { Controller, Get, Module } from '@nestjs/common';

@Controller()
export class StockController {
  @Get('bins')
  bins() {}

  @Get('rows/:n/end')
  rows() {}

  @Get('feeds/daily')
  feeds() {}

  @Get('items/:id')
  item() {}
}

@Module({ controllers: [StockController] })
export class StockModule {}
