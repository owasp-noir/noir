import { Module } from '@nestjs/common';
import { InlineModule } from './modules';

@Module({ imports: [InlineModule] })
export class CoreModule {
  static forRoot() {
    return { module: CoreModule };
  }
}
