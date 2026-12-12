// Not exported: an import of X takes the star re-export instead.
const X = 'wrong';
console.log(X);
export * from './real';
