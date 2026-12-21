module.exports = async function (f) {
  f.get('/kept', async () => 'plain')
}
