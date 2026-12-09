const crypto = require('crypto');
const http = require('http');

const keys = new Map();

function send(response, status, payload) {
  const body = JSON.stringify(payload);
  response.writeHead(status, {
    'content-type': 'application/x-amz-json-1.1',
    'content-length': Buffer.byteLength(body),
  });
  response.end(body);
}

function contextAad(context) {
  return Buffer.from(JSON.stringify(Object.entries(context || {}).sort(([a], [b]) => a.localeCompare(b))));
}

function encryptDataKey(masterKey, plaintext, context) {
  const nonce = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', masterKey, nonce);
  cipher.setAAD(contextAad(context));
  const encrypted = Buffer.concat([cipher.update(plaintext), cipher.final()]);
  return Buffer.concat([nonce, cipher.getAuthTag(), encrypted]);
}

function decryptDataKey(masterKey, wrapped, context) {
  const nonce = wrapped.subarray(0, 12);
  const tag = wrapped.subarray(12, 28);
  const encrypted = wrapped.subarray(28);
  const decipher = crypto.createDecipheriv('aes-256-gcm', masterKey, nonce);
  decipher.setAAD(contextAad(context));
  decipher.setAuthTag(tag);
  return Buffer.concat([decipher.update(encrypted), decipher.final()]);
}

const server = http.createServer(async (request, response) => {
  try {
    const target = request.headers['x-amz-target'] || '';
    const chunks = [];
    for await (const chunk of request) chunks.push(chunk);
    const payload = chunks.length ? JSON.parse(Buffer.concat(chunks).toString()) : {};
    if (!String(request.headers.authorization || '').startsWith('AWS4-HMAC-SHA256 ')) {
      return send(response, 403, { __type: 'InvalidClientTokenId', message: 'Missing AWS signature' });
    }
    if (target === 'TrentService.CreateKey') {
      const keyId = crypto.randomUUID();
      keys.set(keyId, crypto.randomBytes(32));
      return send(response, 200, {
        KeyMetadata: {
          KeyId: keyId,
          Description: payload.Description || '',
          Enabled: true,
          KeyUsage: payload.KeyUsage || 'ENCRYPT_DECRYPT',
          KeySpec: payload.KeySpec || 'SYMMETRIC_DEFAULT',
          KeyManager: 'CUSTOMER',
          CreationDate: Date.now() / 1000,
        },
      });
    }
    if (target === 'TrentService.GenerateDataKey') {
      const masterKey = keys.get(payload.KeyId);
      if (!masterKey) return send(response, 400, { __type: 'NotFoundException', message: 'Key not found' });
      const plaintext = crypto.randomBytes(32);
      const wrapped = encryptDataKey(masterKey, plaintext, payload.EncryptionContext);
      return send(response, 200, {
        CiphertextBlob: wrapped.toString('base64'),
        Plaintext: plaintext.toString('base64'),
        KeyId: payload.KeyId,
      });
    }
    if (target === 'TrentService.Decrypt') {
      const keyId = payload.KeyId || [...keys.keys()][0];
      const masterKey = keys.get(keyId);
      if (!masterKey) return send(response, 400, { __type: 'NotFoundException', message: 'Key not found' });
      const plaintext = decryptDataKey(masterKey, Buffer.from(payload.CiphertextBlob, 'base64'), payload.EncryptionContext);
      return send(response, 200, { Plaintext: plaintext.toString('base64'), KeyId: keyId });
    }
    return send(response, 400, { __type: 'InvalidAction', message: `Unsupported action ${target}` });
  } catch (error) {
    return send(response, 400, { __type: 'KMSInvalidStateException', message: error.message });
  }
});

server.listen(14566, '127.0.0.1', () => console.log('KMS API listening on 14566'));
