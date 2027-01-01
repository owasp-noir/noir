import { Controller, Get, Module } from '@nestjs/common';
import { NestFactory } from '@nestjs/core';

@Controller('trail')
export class TrailController {
  @Get(':y')
  trail() {}
}

@Controller('auth')
export class AuthController {
  @Get()
  root() {}

  @Get('login')
  login() {}
}

@Controller('open')
export class OpenController {
  @Get(':n')
  open() {}
}

@Module({ controllers: [TrailController, AuthController, OpenController] })
export class ElevenModule {}

async function bootstrap() {
  const app = await NestFactory.create(ElevenModule);
  app.setGlobalPrefix('v11', { exclude: ['trail/:x/', 'auth/{*path}/', 'open/*'] });
  await app.listen(3002);
}
bootstrap();
