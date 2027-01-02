import { Module } from '@nestjs/common';
import { RouterModule } from '@nestjs/core';
import { twiceLast } from './tables';

// TwiceModule is mounted here and by AppModule.
@Module({ imports: [RouterModule.register(twiceLast)] })
export class FeatureModule {}
