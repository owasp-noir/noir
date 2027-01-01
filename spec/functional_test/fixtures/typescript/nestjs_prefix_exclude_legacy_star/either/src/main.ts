import { Controller, Get, Module } from '@nestjs/common';
import { NestFactory } from '@nestjs/core';

@Controller('auth')
export class AuthController {
  @Get('login')
  login() {}
}

@Controller('seats')
export class SeatController {
  @Get(':n')
  seat() {}
}

@Module({ controllers: [AuthController, SeatController] })
export class EitherModule {}

async function bootstrap() {
  const app = await NestFactory.create(EitherModule);
  app.setGlobalPrefix('v9', { exclude: ['auth/*', 'seats/:id'] });
  await app.listen(3003);
}
bootstrap();
