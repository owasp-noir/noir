async function manual (f) {
  f.get('/man', async () => 'manual')
}
manual[Symbol.for('skip-override')] = true
module.exports = manual
