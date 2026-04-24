import Foundation
import MultipeerConnectivity

final class MultipeerGameSession: NSObject {
    static let serviceType = "ar-tag-game"

    let myPeerID: MCPeerID

    var onPacket: ((NetworkPacket, MCPeerID) -> Void)?
    var onPeerStateChanged: ((MCPeerID, MCSessionState) -> Void)?
    var onError: ((String) -> Void)?

    private let session: MCSession
    private let advertiser: MCNearbyServiceAdvertiser
    private let browser: MCNearbyServiceBrowser

    init(displayName: String) {
        let safeDisplayName = String(displayName.prefix(40))
        myPeerID = MCPeerID(displayName: safeDisplayName)
        session = MCSession(peer: myPeerID, securityIdentity: nil, encryptionPreference: .required)
        advertiser = MCNearbyServiceAdvertiser(peer: myPeerID, discoveryInfo: nil, serviceType: Self.serviceType)
        browser = MCNearbyServiceBrowser(peer: myPeerID, serviceType: Self.serviceType)
        super.init()
        session.delegate = self
        advertiser.delegate = self
        browser.delegate = self
    }

    var connectedPeers: [MCPeerID] {
        session.connectedPeers
    }

    func start() {
        advertiser.startAdvertisingPeer()
        browser.startBrowsingForPeers()
    }

    func stop() {
        advertiser.stopAdvertisingPeer()
        browser.stopBrowsingForPeers()
        session.disconnect()
    }

    func sendToAll(_ packet: NetworkPacket, reliably: Bool) {
        send(packet, to: session.connectedPeers, reliably: reliably)
    }

    func send(_ packet: NetworkPacket, to peers: [MCPeerID], reliably: Bool) {
        guard !peers.isEmpty else { return }

        do {
            let data = try NetworkCodec.encode(packet)
            try session.send(data, toPeers: peers, with: reliably ? .reliable : .unreliable)
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.onError?("Network send failed: \(error.localizedDescription)")
            }
        }
    }
}

extension MultipeerGameSession: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        DispatchQueue.main.async { [weak self] in
            self?.onPeerStateChanged?(peerID, state)
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        do {
            let packet = try NetworkCodec.decode(data)
            DispatchQueue.main.async { [weak self] in
                self?.onPacket?(packet, peerID)
            }
        } catch {
            DispatchQueue.main.async { [weak self] in
                self?.onError?("Network decode failed: \(error.localizedDescription)")
            }
        }
    }

    func session(_ session: MCSession, didReceive stream: InputStream, withName streamName: String, fromPeer peerID: MCPeerID) {}

    func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {}

    func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {}

    func session(
        _ session: MCSession,
        didReceiveCertificate certificate: [Any]?,
        fromPeer peerID: MCPeerID,
        certificateHandler: @escaping (Bool) -> Void
    ) {
        certificateHandler(true)
    }
}

extension MultipeerGameSession: MCNearbyServiceAdvertiserDelegate {
    func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        let canAccept = session.connectedPeers.count < GameConstants.maxPlayers - 1
        invitationHandler(canAccept, canAccept ? session : nil)
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.onError?("Advertising failed: \(error.localizedDescription)")
        }
    }
}

extension MultipeerGameSession: MCNearbyServiceBrowserDelegate {
    func browser(_ browser: MCNearbyServiceBrowser, foundPeer peerID: MCPeerID, withDiscoveryInfo info: [String: String]?) {
        guard peerID != myPeerID,
              !session.connectedPeers.contains(peerID),
              session.connectedPeers.count < GameConstants.maxPlayers - 1
        else {
            return
        }

        browser.invitePeer(peerID, to: session, withContext: nil, timeout: 10)
    }

    func browser(_ browser: MCNearbyServiceBrowser, lostPeer peerID: MCPeerID) {}

    func browser(_ browser: MCNearbyServiceBrowser, didNotStartBrowsingForPeers error: Error) {
        DispatchQueue.main.async { [weak self] in
            self?.onError?("Browsing failed: \(error.localizedDescription)")
        }
    }
}
