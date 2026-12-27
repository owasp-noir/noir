import { Controller, Route, Get } from 'tsoa';

@Route('view')
export class ViewController extends Controller {
  @Get()
  view() { return <div>hello</div>; }
}
