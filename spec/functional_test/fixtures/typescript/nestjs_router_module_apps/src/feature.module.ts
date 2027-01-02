import { Module } from '@nestjs/common';
import { SharedModule } from './modules';

const shared = [SharedModule];

@Module({ imports: [...shared] })
export class FeatureModule {}
