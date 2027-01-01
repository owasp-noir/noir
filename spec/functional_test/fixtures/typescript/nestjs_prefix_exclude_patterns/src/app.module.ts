import { Module } from '@nestjs/common';
import { RouterModule } from '@nestjs/core';
import * as controllers from './app.controller';
import { OpsController } from './ops.controller';

@Module({ controllers: [OpsController] })
export class OpsModule {}

@Module({
  imports: [OpsModule, RouterModule.register([{ path: 'ops', module: OpsModule }])],
  controllers: Object.values(controllers),
})
export class AppModule {}
