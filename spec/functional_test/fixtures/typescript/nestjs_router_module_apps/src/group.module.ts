import { Module } from '@nestjs/common';
import { RouterModule } from '@nestjs/core';
import { GroupedModule, ListedModule } from './modules';

// One list for the imports, the exports and the table.
const members = [GroupedModule, ListedModule];

@Module({
  imports: [...members, RouterModule.register([{ path: 'group', module: GroupModule, children: [...members] }])],
  exports: [...members],
})
export class GroupModule {}
