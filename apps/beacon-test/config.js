/*
  Beacon's config.js for the test instance on Gembernodes. The init container copies it over the
  repository's own config.js. The settings match that file; only the logins differ: the one
  account is the admin code from the 1Password item beacon-test-secrets (BEACON_ADMIN_CODE),
  so none of the real event's codes work here. Without the item nobody can log in.
*/
SYSTEM_DETAILS = {
  appname: 'BEACON',
  appdescription: 'broadcasting & information services. Powered by EOS IT.',
  tagline: 'Test instance on Gembernodes.',
}

SYSTEM_SETTINGS = {
  port: 5001,
  voiceEnabled: true,
  ICDateEnabled: true,
  yearOffset: 0,
  controlRequiresLogin: true, /* from eos-beacon#38: commands only from a logged-in admin panel */
}

APPLICATION_DEFAULTS = {
  defaultSecurityLevel: "Code green - All clear",
}

function accountObj(logincode, loginRank) {
  this.logincode = logincode;
  this.loginRank = loginRank;
}

/* Rank 4 = admin (1 general use, 2 medical, 3 customs). */
const adminCode = (process.env.BEACON_ADMIN_CODE || '').trim();
const VALID_ACCOUNTS = adminCode ? [new accountObj(adminCode, '4')] : [];
console.log(adminCode
  ? '(i) test instance: admin login enabled'
  : '(!) test instance: BEACON_ADMIN_CODE is not set, so nobody can log in');

exports.cfg = SYSTEM_DETAILS;
exports.sys = SYSTEM_SETTINGS;
exports.data = APPLICATION_DEFAULTS;
exports.accounts = VALID_ACCOUNTS;
