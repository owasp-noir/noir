import { Controller, Get, Module, VersioningType } from '@nestjs/common';
import { NestFactory } from '@nestjs/core';

@Controller({ path: 'alive', version: '1' })
export class AliveController {
  @Get(':x')
  alive() {}
}

@Controller({ path: 'papers', version: '1' })
export class PaperController {
  @Get('x')
  paper() {}
}

@Module({ controllers: [AliveController, PaperController] })
export class NineModule {}

async function bootstrap() {
  const app = await NestFactory.create(NineModule);
  app.setGlobalPrefix('nine', { exclude: ['v1/alive/:id', 'papers/(.*)'] });
  app.enableVersioning({ type: VersioningType.URI });
  await app.listen(3004);
}
bootstrap();
