module.exports = async (f) => { f.get('/actions', async (req) => req.params.id) }
