import { add } from 'biggystring'
import {
  EventSubscription,
  NativeEventEmitter,
  NativeModules
} from 'react-native'

import {
  Addresses,
  InfoResponse,
  InitializerConfig,
  Network,
  PrivateBalanceResponse,
  PrivateTransactionsResponse,
  SaplingSpendingKey,
  ShieldFundsInfo,
  SpendFailure,
  SpendInfo,
  SpendSuccess,
  SynchronizerCallbacks,
  Transaction,
  UnifiedViewingKey,
  ChannelKeysRequest,
  ChannelKeysResponse,
  EncryptedPayload
} from './types'
export * from './types'

const { VerusLightClient } = NativeModules

type Callback = (...args: any[]) => any

let synchronizerInstance: Synchronizer | null = null;

export const Tools = {
  bech32Decode: async (
    bech32Key: string
  ): Promise<String> => {
    const result = await VerusLightClient.bech32Decode(bech32Key)
    return result
  },
  deterministicSeedBytes: async (
    seed: string
  ): Promise<String> => {
    const result = await VerusLightClient.deterministicSeedBytes(seed);
    return result
  },
  deriveViewingKey: async (
    extsk?: string,
    seedBytesHex?: string,
    network: Network = 'VRSC'
  ): Promise<UnifiedViewingKey> => {
    const result = await VerusLightClient.deriveViewingKey(extsk, seedBytesHex, network)
    return result
  },
  deriveSaplingSpendingKey: async (
    seedBytesHex: string,
    network: Network = 'VRSC'
  ): Promise<SaplingSpendingKey> => {
    const result = await VerusLightClient.deriveSaplingSpendingKey(seedBytesHex, network)
    return result
  },
  deriveShieldedAddress: async (
    extsk?: string,
    seedBytesHex?: string,
    network: Network = 'VRSC'
  ): Promise<String> => {
    const result = await VerusLightClient.deriveShieldedAddress(extsk, seedBytesHex, network)
    return result
  },
  getBirthdayHeight: async (host: string, port: number): Promise<number> => {
    const result = await VerusLightClient.getBirthdayHeight(host, port)
    return result
  },
  /**
   * Valu: the version of recent-birthday support in this native module, or 0 when it has none.
   * Version 1: `initialize` resolves a checked Verus tree state for any birthday, and
   * `getNewWalletBirthday` exists. iOS and Android report it.
   */
  recentBirthdaySupport: (): number => {
    const constants =
      typeof VerusLightClient?.getConstants === 'function'
        ? VerusLightClient.getConstants()
        : VerusLightClient
    const version = Number(constants?.recentBirthdaySupport)
    return Number.isInteger(version) && version > 0 ? version : 0
  },
  /**
   * Valu: the birthday for a wallet whose seed the app has just made: the server tip minus a
   * reorg margin, else the newest bundled Verus checkpoint, else the Sapling activation.
   */
  getNewWalletBirthday: async (
    host: string,
    port: number,
    network: Network
  ): Promise<{ height: number; source: string }> => {
    return await VerusLightClient.getNewWalletBirthday(host, port, network)
  },
  isValidAddress: async (
    address: string,
    network: Network = 'VRSC'
  ): Promise<boolean> => {
    const result = await VerusLightClient.isValidAddress(address, network)
    return result
  },

  /**
   * Derives a deterministic z-address for encrypted communicatoin between two parties.
   * @param {string | null} seed The user's wallet seed as a hex string. Can be null if spendingKey is provided.
   * @param {string | null} spendingKey The user's extended spending key. Can be null if seed is provided.
   * @param {string | null} fromId A unique identifier for the sender (e.g., a hex-encoded VerusID). Can be null.
   * @param {string | null} toId A unique identifier for the recipient (e.g., a hex-encoded VerusID). Can be null.
   * @param {number} hdIndex The HD account index to use if deriving from a seed. Defaults to 0.
   * @param {number} encryptionIndex The index for the final encryption key derivation. Defaults to 0.
   * @param {boolean} returnSecret If true, the derived extended spending key will be included in the result. Defaults to false.
   * @returns {Promise<{address: string, fullViewingKey: string, spendingKey?: string}>} A promise that resolves with a ChannelKeys object.
   */
  async getVerusEncryptionAddress(
    params: ChannelKeysRequest
  ): Promise<ChannelKeysResponse> {
    return VerusLightClient.zGetEncryptionAddress(
      params.mnemonicSeed ?? null,
      params.extsk ?? null,
      params.fromId ?? null,
      params.toId ?? null,
      params.hdIndex ?? -1,
      params.encryptionIndex ?? 0,
      params.returnSecret ?? false,
    );
  },
  /**
   * Encrypts data for a given z-address.
   * @param {string} address The recipient's z-address.
   * @param {string} dataToEncrypt The plaintext message to encrypt.
   * @param {boolean} returnSsk If true, the symmetric key used for encryption will be returned. Defaults to false.
   * @returns {Promise<{ephemeralPublicKey: string, ciphertext: string, symmetricKey?: string}>} A promise that resolves with an EncryptedPayload object.
   */
  async encryptVerusData(
    address: string,
    dataToEncrypt: string,
    returnSsk: boolean = false
  ): Promise<EncryptedPayload> {
    return VerusLightClient.encryptVerusData(address, dataToEncrypt, returnSsk);
  },

  /**
   * Decrypts data with ivk + epk or ssk.
   * @param {string | null} fvkHex The recipient's hex-encoded full viewing key. Not needed if sskHex is provided.
   * @param {string | null} epkHex The sender's hex-encoded ephemeral public key. Not needed if sskHex is provided.
   * @param {string} ciphertextHex The hex-encoded encrypted message.
   * @param {string | null} sskHex The hex-encoded symmetric session key. If provided, fvkHex and epkHex are ignored.
   * @returns {Promise<string>} A promise that resolves with the decrypted plaintext message.
   */
   async decryptVerusData(
    ivkHex: string | null,
    epkHex: string | null,
    dataToDecrypt: string,
    sskHex: string | null
  ): Promise<string> {
    return VerusLightClient.decryptVerusData(ivkHex, epkHex, dataToDecrypt, sskHex);
  },
};

export class Synchronizer {
  eventEmitter: NativeEventEmitter
  subscriptions: EventSubscription[]
  alias: string
  network: string

  constructor(alias: string, network: string) {
    this.eventEmitter = new NativeEventEmitter(VerusLightClient)
    this.subscriptions = []
    this.alias = alias
    this.network = network
  }

  async stop(): Promise<string> {
    this.unsubscribe()
    const { alias, network } = this
    const result = await VerusLightClient.stop(alias)
    this.releaseIfStill(alias, network)
    return result
  }

  async stopAndDeleteWallet(): Promise<boolean> {
    this.unsubscribe()
    const { alias, network } = this
    const result = await VerusLightClient.stopAndDeleteWallet(alias)
    this.releaseIfStill(alias, network)
    return result
  }

  // Valu: a stop that settles late may find this wrapper taken by another wallet (setIdentity).
  // Drop the shared wrapper only while it still belongs to the wallet that was stopped.
  private releaseIfStill(alias: string, network: string): void {
    if (
      synchronizerInstance === this &&
      this.alias === alias &&
      this.network === network
    ) {
      synchronizerInstance = null
    }
  }

  async initialize(initializerConfig: InitializerConfig): Promise<void> {
    if (
      this.alias !== initializerConfig.alias ||
      this.network !== initializerConfig.networkName
    ) {
      this.setIdentity(initializerConfig.alias, initializerConfig.networkName)
    }

    await VerusLightClient.initialize(
      initializerConfig.mnemonicSeed,
      initializerConfig.wif,
      initializerConfig.extsk,
      initializerConfig.birthdayHeight,
      initializerConfig.alias,
      initializerConfig.networkName,
      initializerConfig.defaultHost,
      initializerConfig.defaultPort,
      initializerConfig.newWallet
    )
  }

  async getInfo(): Promise<InfoResponse> {
    const result = await VerusLightClient.getInfo(this.alias)
    return result
  }

  async getPrivateBalance(): Promise<PrivateBalanceResponse> {
    const result = await VerusLightClient.getPrivateBalance(this.alias)
    return result
  }

  async getPrivateTransactions(): Promise<PrivateTransactionsResponse> {
    const result = await VerusLightClient.getPrivateTransactions(this.alias)
    return result
  }

  async getUnifiedAddress(): Promise<Addresses> {
    const result = await VerusLightClient.getUnifiedAddress(this.alias)
    return result
  }

  async getSaplingAddress(): Promise<string> {
    const result = await VerusLightClient.getSaplingAddress(this.alias)
    return result
  }

  async getLatestNetworkHeight(): Promise<number> {
    const result = await VerusLightClient.getLatestNetworkHeight(this.alias)
    return result
  }

  async rescan(): Promise<void> {
    await VerusLightClient.rescan(this.alias)
  }

  async sendToAddress(
    spendInfo: SpendInfo
  ): Promise<SpendSuccess | SpendFailure> {
    const result = await VerusLightClient.sendToAddress(
      this.alias,
      spendInfo.zatoshi,
      spendInfo.toAddress,
      spendInfo.memo,
      spendInfo.extsk,
      spendInfo.mnemonicSeed
    )
    return result
  }

  async shieldFunds(shieldFundsInfo: ShieldFundsInfo): Promise<Transaction> {
    const result = await VerusLightClient.shieldFunds(
      this.alias,
      shieldFundsInfo.seed,
      shieldFundsInfo.memo,
      shieldFundsInfo.threshold
    )
    return result
  }

  // Events

  subscribe({
    onBalanceChanged,
    onStatusChanged,
    onTransactionsChanged,
    onUpdate
  }: SynchronizerCallbacks): void {
    this.setListener('BalanceEvent', event => {
      const {
        transparentAvailableZatoshi = '0',
        transparentTotalZatoshi = '0',
        saplingAvailableZatoshi = '0',
        saplingTotalZatoshi = '0'
      } = event

      event.availableZatoshi = add(
        transparentAvailableZatoshi,
        saplingAvailableZatoshi
      )
      event.totalZatoshi = add(transparentTotalZatoshi, saplingTotalZatoshi)
      onBalanceChanged(event)
    })
    this.setListener('StatusEvent', onStatusChanged)
    this.setListener('TransactionEvent', onTransactionsChanged)
    this.setListener('UpdateEvent', onUpdate)
  }

  private setListener<T>(
    eventName: string,
    callback: Callback = (t: any) => null
  ): void {
    this.subscriptions.push(
      this.eventEmitter.addListener(eventName, arg =>
        arg.alias === this.alias ? callback(arg) : null
      )
    )
  }

  setIdentity(alias: string, network: string) {
    this.unsubscribe()
    this.alias = alias
    this.network = network
  }

  unsubscribe(): void {
    this.subscriptions.forEach(subscription => {
      subscription.remove()
    })
  }
}

export const getSynchronizerInstance = (
  alias: string,
  network: string
): Synchronizer => {
  if (!synchronizerInstance) {
    synchronizerInstance = new Synchronizer(alias, network)
  } else if (
    synchronizerInstance.alias !== alias ||
    synchronizerInstance.network !== network
  ) {
    synchronizerInstance.setIdentity(alias, network)
  }

  return synchronizerInstance
}

export const makeSynchronizer = async (
  initializerConfig: InitializerConfig
): Promise<Synchronizer> => {
  const sync = getSynchronizerInstance(
    initializerConfig.alias,
    initializerConfig.networkName
  )
  await sync.initialize(initializerConfig)
  return sync
}

