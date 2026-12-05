const { sharedTable } = require('./shared_table');

sharedTable['/promo'] = sharedTable['/coupons'];

module.exports = sharedTable;
