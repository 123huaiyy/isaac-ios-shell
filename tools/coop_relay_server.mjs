#!/usr/bin/env node
/**
 * coop_relay_server.mjs -- Zero-dependency UDP NAT-traversal relay for Isaac-iOS
 * & companion PC EOSSDK-Win32-Shipping.dll co-op proxy.
 *
 * Wire protocol (identical to runtime/host/src/host_eos_coop.c):
 *   - "ISLB" (76 bytes): Lobby discovery beacon (broadcast to all peers in same room/subnet)
 *   - "ISP2" (28 + N bytes): EOS_P2P packet (routed to all other active peers in same room)
 *   - "IRLY" (4 + 16 + payload): Optional room-code tagged envelope [4:"IRLY"][16:roomCode][inner]
 *
 * Usage:
 *   node tools/coop_relay_server.mjs [port=25093]
 */
import dgram from 'node:dgram';

const PORT = Number(process.argv[2] || process.env.ISAAC_RELAY_PORT || 25093);
const PEER_TTL_MS = 45_000;

// roomKey -> Map<"ip:port", { address, port, puid, lastSeen }>
const rooms = new Map();

const sock = dgram.createSocket('udp4');

function touchPeer(roomKey, rinfo, puid) {
  let peers = rooms.get(roomKey);
  if (!peers) {
    peers = new Map();
    rooms.set(roomKey, peers);
  }
  const key = `${rinfo.address}:${rinfo.port}`;
  peers.set(key, { address: rinfo.address, port: rinfo.port, puid, lastSeen: Date.now() });
  return { peers, selfKey: key };
}

sock.on('message', (msg, rinfo) => {
  if (msg.length < 8) return;
  let roomKey = 'DEFAULT';
  let payload = msg;

  const magic = msg.subarray(0, 4).toString('ascii');
  if (magic === 'IRLY' && msg.length >= 24) {
    roomKey = msg.subarray(4, 20).toString('ascii').replace(/\0+$/, '') || 'DEFAULT';
    payload = msg.subarray(20);
  }

  const innerMagic = payload.subarray(0, 4).toString('ascii');
  if (innerMagic !== 'ISLB' && innerMagic !== 'ISP2') return;

  const puid = payload.readUInt32LE(4);
  const { peers, selfKey } = touchPeer(roomKey, rinfo, puid);

  const now = Date.now();
  for (const [k, peer] of peers.entries()) {
    if (now - peer.lastSeen > PEER_TTL_MS) {
      peers.delete(k);
      continue;
    }
    if (k === selfKey) continue;
    sock.send(payload, peer.port, peer.address);
  }
});

sock.on('listening', () => {
  const addr = sock.address();
  console.log(`[Isaac-Coop-Relay] Listening on UDP ${addr.address}:${addr.port}`);
});

sock.bind(PORT);
