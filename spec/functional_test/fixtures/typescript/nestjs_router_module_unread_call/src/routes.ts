import { AloneModule, CalledModule, KidModule, MappedModule, PushedModule, SpreadModule, ThirdModule } from './modules';

export const routes = [
  { path: 'wrong', module: CalledModule },
  { path: 'wrong', module: SpreadModule },
  { path: 'wrong', module: MappedModule },
  { path: 'wrong', module: PushedModule },
  { path: 'wrong', module: ThirdModule },
  { path: 'wrong', module: KidModule },
  { path: 'alone', module: AloneModule },
];
