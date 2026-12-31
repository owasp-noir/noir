import { Body, Controller, Get, Post, Query } from '@nestjs/common';
import CursorInput, { type Search as SearchQuery } from './models.js';
import { CreateInput } from './schema.js';

@Controller('precision')
export class ItemsController {
  @Get('search')
  search(@Query() input: SearchQuery) { return input; }

  @Post('create')
  create(@Body() input: CreateInput) { return input; }

  @Get('cursor')
  cursor(@Query() input: CursorInput) { return input; }

  @Get('static-decoy')
  static factory() { return {}; }
}
