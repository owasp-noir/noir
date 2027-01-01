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

@Controller('public')
export class PublicController {
  @Get(':n')
  item() {}
}

@Module({ controllers: [TrailController, AuthController, PublicController] })
export class TwelveModule {}

async function bootstrap() {
  const app = await NestFactory.create(TwelveModule);
  app.setGlobalPrefix('v12', { exclude: ['trail/:x/', 'auth/{*path}/', 'public/*'] });
  await app.listen(3003);
}
bootstrap();
