import { Controller, Route, Get, Query } from 'tsoa';

@Route('common')
export class CommonController extends Controller {
  @Get()
  list(@Query() q: string) { return q; }
}
