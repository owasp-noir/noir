import { Controller, Route, Get, Query } from 'tsoa';
import { RouteNames } from './paths';

@Route(RouteNames.Esm)
export class EsmController extends Controller {
  @Get()
  list(@Query() q: string) { return q; }
}
