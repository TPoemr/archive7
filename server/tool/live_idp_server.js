const fs = require('fs');
const path = require('path');
const { createRequire } = require('module');
const requireLocal = createRequire(path.join(__dirname, '../.runtime/live-idp/package.json'));
const ldap = requireLocal('ldapjs');
const { Provider } = requireLocal('oidc-provider');
const S3rver = requireLocal('s3rver');

const ISSUER = 'http://127.0.0.1:18080';
const CLIENT_ID = 'archive7-desktop';
const CLIENT_SECRET = 'integration-client-secret';
const REDIRECT_URI = 'http://127.0.0.1:18082/v1/auth/oidc/callback';
const OIDC_USER = 'live-oidc-alice';
const OIDC_PASSWORD = 'integration-password';
const LDAP_USER_DN = 'uid=ldap-alice,ou=people,dc=example,dc=com';
const LDAP_PASSWORD = 'integration-password';

const accounts = {
  [OIDC_USER]: {
    accountId: OIDC_USER,
    username: OIDC_USER,
    name: 'Alice Live OIDC',
    email: 'alice@example.com',
    password: OIDC_PASSWORD,
  },
};

const provider = new Provider(ISSUER, {
  clients: [{
    client_id: CLIENT_ID,
    client_secret: CLIENT_SECRET,
    grant_types: ['authorization_code', 'refresh_token'],
    response_types: ['code'],
    redirect_uris: [REDIRECT_URI],
    token_endpoint_auth_method: 'client_secret_basic',
    scope: 'openid profile email',
  }],
  claims: {
    openid: ['sub'],
    profile: ['name', 'preferred_username'],
    email: ['email'],
  },
  conformIdTokenClaims: true,
  features: { devInteractions: { enabled: true } },
  findAccount: async (_ctx, id) => {
    const account = accounts[id];
    if (!account) return undefined;
    return {
      accountId: account.accountId,
      claims: async () => ({
        sub: account.accountId,
        name: account.name,
        preferred_username: account.username,
        email: account.email,
        email_verified: true,
      }),
    };
  },
});

const app = provider.app;
app.use(async (ctx, next) => {
  if (!ctx.path.startsWith('/interaction/')) return next();
  const details = await provider.interactionDetails(ctx.req, ctx.res);
  if (ctx.method === 'GET') {
    if (details.prompt.name === 'login') {
      ctx.type = 'html';
      ctx.body = `<!doctype html><html><body><form method="post" action="${ctx.path}/login"><input name="username" value="live-oidc-alice"><input type="password" name="password"><button>Login</button></form></body></html>`;
    } else if (details.prompt.name === 'consent') {
      ctx.type = 'html';
      ctx.body = `<!doctype html><html><body><form method="post" action="${ctx.path}/consent"><button>Authorize</button></form></body></html>`;
    } else {
      ctx.status = 400;
      ctx.body = 'Unsupported interaction';
    }
    return;
  }
  const chunks = [];
  for await (const chunk of ctx.req) chunks.push(chunk);
  const body = new URLSearchParams(Buffer.concat(chunks).toString());
  if (ctx.path.endsWith('/login')) {
    const username = body.get('username');
    const password = body.get('password');
    const account = accounts[username];
    if (!account || account.password !== password) {
      ctx.status = 401;
      ctx.body = 'Invalid credentials';
      return;
    }
    await provider.interactionFinished(ctx.req, ctx.res, {
      login: { accountId: account.accountId },
    }, { mergeWithLastSubmission: false });
    return;
  }
  if (ctx.path.endsWith('/consent')) {
    const grant = new provider.Grant({
      accountId: details.session.accountId,
      clientId: details.params.client_id,
    });
    for (const scope of ['openid', 'profile', 'email']) grant.addOIDCScope(scope);
    await provider.interactionFinished(ctx.req, ctx.res, {
      consent: { grantId: await grant.save() },
    }, { mergeWithLastSubmission: true });
    return;
  }
  ctx.status = 404;
});
const ldapServer = ldap.createServer();
ldapServer.bind('ou=people,dc=example,dc=com', (req, res, next) => {
  if (req.dn.toString().toLowerCase() !== LDAP_USER_DN.toLowerCase() || req.credentials !== LDAP_PASSWORD) {
    return next(new ldap.InvalidCredentialsError());
  }
  res.end();
  return next();
});
ldapServer.search('ou=people,dc=example,dc=com', (req, res, next) => {
  const attributes = {
    objectClass: ['inetOrgPerson', 'organizationalPerson', 'person', 'top'],
    uid: 'ldap-alice',
    cn: 'Alice Live LDAP',
    sn: 'LDAP',
    givenName: 'Alice',
    mail: 'ldap-alice@example.com',
  };
  if (req.filter.matches(attributes)) {
    res.send({ dn: LDAP_USER_DN, attributes });
  }
  res.end();
  return next();
});

app.listen(18080, '127.0.0.1', () => console.log('OIDC provider listening on 18080'));
ldapServer.listen(1389, '127.0.0.1', () => console.log('LDAP server listening on 1389'));
const s3Directory = path.join(__dirname, '../.runtime/s3rver-data');
fs.mkdirSync(s3Directory, { recursive: true });
new S3rver({
  address: '127.0.0.1',
  port: 19000,
  directory: s3Directory,
  silent: true,
  vhostBuckets: false,
  allowMismatchedSignatures: true,
}).run(() => console.log('S3 API listening on 19000'));
require('./live_kms_server.js');
