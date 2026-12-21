module.exports = async (f) => { f.get('/', async (req) => `${req.params.org}/${req.params.team}`) }
