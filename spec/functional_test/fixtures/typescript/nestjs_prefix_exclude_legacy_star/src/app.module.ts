import { Module } from '@nestjs/common';
import { AppController, MidController, OldController } from './app.controller';

@Module({ controllers: [OldController, MidController, AppController] })
export class AppModule {}
