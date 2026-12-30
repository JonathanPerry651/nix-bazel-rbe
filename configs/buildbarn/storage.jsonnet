local stateDir = std.extVar('BB_STATE_DIR');

{
  grpcServers: [{
    listenAddresses: ['127.0.0.1:8980'],
    authenticationPolicy: { allow: {} },
  }],
  schedulers: {
    '': { endpoint: { address: '127.0.0.1:8982' } },
  },
  maximumMessageSizeBytes: 16 * 1024 * 1024,
  contentAddressableStorage: {
    backend: {
      'local': {
        keyLocationMap: {
          inMemory: { entries: 65536 },
          maximumGetAttempts: 16,
          maximumPutAttempts: 64,
        },
        oldBlocks: 2,
        currentBlocks: 4,
        newBlocks: 2,
        blocksOnBlockDevice: {
          source: {
            file: {
              path: stateDir + '/cas-blocks',
              sizeBytes: 16 * 1024 * 1024 * 1024,
            },
          },
          spareBlocks: 2,
        },
      },
    },
    getAuthorizer: { allow: {} },
    putAuthorizer: { allow: {} },
    findMissingAuthorizer: { allow: {} },
  },
  actionCache: {
    backend: {
      completenessChecking: {
        backend: {
          'local': {
            keyLocationMap: {
              inMemory: { entries: 16384 },
              maximumGetAttempts: 16,
              maximumPutAttempts: 64,
            },
            oldBlocks: 2,
            currentBlocks: 4,
            newBlocks: 1,
            blocksInMemory: {
              blockSizeBytes: 4 * 1024 * 1024,
            },
          },
        },
        maximumTotalTreeSizeBytes: 64 * 1024 * 1024,
      },
    },
    getAuthorizer: { allow: {} },
    putAuthorizer: { allow: {} },
  },
  executeAuthorizer: { allow: {} },
}
