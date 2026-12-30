{
  clientGrpcServers: [{
    listenAddresses: ['127.0.0.1:8982'],
    authenticationPolicy: { allow: {} },
  }],
  workerGrpcServers: [{
    listenAddresses: ['127.0.0.1:8983'],
    authenticationPolicy: { allow: {} },
  }],
  contentAddressableStorage: {
    grpc: { client: { address: '127.0.0.1:8980' } },
  },
  maximumMessageSizeBytes: 16 * 1024 * 1024,
  executeAuthorizer: { allow: {} },
  synchronizeAuthorizer: { allow: {} },
  modifyDrainsAuthorizer: { allow: {} },
  killOperationsAuthorizer: { allow: {} },
  platformQueueWithNoWorkersTimeout: '900s',
  actionRouter: {
    simple: {
      platformKeyExtractor: { action: {} },
      invocationKeyExtractors: [{ toolInvocationId: {} }],
      initialSizeClassAnalyzer: {
        defaultExecutionTimeout: '600s',
        maximumExecutionTimeout: '1200s',
      },
    },
  },
}
