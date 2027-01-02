import { Module } from '@nestjs/common';
import { RouterModule } from '@nestjs/core';
import { built } from './built';
import { AloneModule, CalledModule, KidModule, MappedModule, ParentModule, PushedModule, SpreadModule, ThirdModule } from './modules';
import { routes } from './routes';

function called() {
  return [{ path: 'fcalled', module: CalledModule }];
}
function spread() {
  return [{ path: 'fspread', module: SpreadModule }];
}
const pushed = [];
pushed.push({ path: 'fpushed', module: PushedModule });

@Module({
  imports: [
    CalledModule,
    SpreadModule,
    MappedModule,
    PushedModule,
    ThirdModule,
    KidModule,
    AloneModule,
    ParentModule,
    RouterModule.register(routes),
    RouterModule.register(called()),
    RouterModule.register([...spread()]),
    RouterModule.register([{ path: 'm', module: MappedModule }].map((r) => ({ ...r, path: 'fmapped' }))),
    RouterModule.register(pushed),
    RouterModule.register(built),
    RouterModule.register([{ path: 'p', module: ParentModule, children: [KidModule, ...(process.env.NONE ? [ParentModule] : [])] }]),
  ],
})
export class AppModule {}
