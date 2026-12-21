package rabbitmq

import (
	"context"
	"encoding/binary"
	"io"
	"net"
	"strconv"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	amqp "github.com/rabbitmq/amqp091-go"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/queue"
)

// RabbitMQ can close a channel, with a 406 for example, and leave the connection up. Each retry
// used to dial a new connection and drop the old one without closing it, so its socket and its
// heartbeat goroutine stayed alive. The processor retries a dropped subscription without limit,
// so one replica could collect these for as long as it ran.
func TestSubscribeReusesTheConnectionWhenOnlyTheChannelCloses(t *testing.T) {
	peer := startAMQPPeer(t, dropChannel, 7)
	r := newPeerQueue(t, peer)

	for range 7 {
		require.ErrorIs(t, returned(t, subscribe(context.Background(), r)), queue.ErrClosed)
	}

	assert.Equal(t, int32(7), peer.consumes.Load(), "every subscription consumed again")
	assert.Equal(t, int32(1), peer.accepted.Load(), "connections dialled")
	assert.Equal(t, int32(1), peer.open.Load(), "connections still open")
}

// A closed connection leaves nothing to reuse. The next subscription has to dial a new one and
// consume on it, and the dropped connections have to be gone, not held open.
func TestSubscribeRedialsWhenTheConnectionCloses(t *testing.T) {
	peer := startAMQPPeer(t, dropConnection, 3)
	r := newPeerQueue(t, peer)

	for range 3 {
		require.ErrorIs(t, returned(t, subscribe(context.Background(), r)), queue.ErrClosed)
	}

	// The peer leaves the fourth subscription alone, so its connection is the only one it holds.
	ctx, cancel := context.WithCancel(context.Background())
	done := subscribe(ctx, r)

	assert.EventuallyWithT(t, func(c *assert.CollectT) {
		assert.Equal(c, int32(4), peer.consumes.Load(), "subscriptions that consumed")
		assert.Equal(c, int32(1), peer.open.Load(), "connections still open")
	}, 5*time.Second, 10*time.Millisecond)
	assert.Equal(t, int32(4), peer.accepted.Load(), "a new connection after each drop")

	cancel()

	assert.NoError(t, returned(t, done))
}

// subscribe starts one Subscribe and hands back what it ends with.
func subscribe(ctx context.Context, r *RabbitMQ) <-chan error {
	done := make(chan error, 1)

	go func() {
		var wg sync.WaitGroup

		done <- r.Subscribe(ctx, make(chan queue.Message), &wg)
	}()

	return done
}

// returned waits for a Subscribe to end, and fails the test rather than hang the suite.
func returned(t *testing.T, done <-chan error) error {
	t.Helper()

	select {
	case err := <-done:
		return err
	case <-time.After(5 * time.Second):
		t.Fatal("Subscribe did not return")

		return nil
	}
}

// newPeerQueue connects the adapter to the peer as the processor would, without declaring queues.
func newPeerQueue(t *testing.T, peer *amqpPeer) *RabbitMQ {
	t.Helper()

	r, err := NewQueue(queue.NewQueueOpts{
		Host:          "127.0.0.1",
		Port:          strconv.Itoa(peer.port),
		Username:      "u",
		Password:      "p",
		PrefetchCount: 1,
	})
	require.NoError(t, err)

	t.Cleanup(func() { r.Close(context.Background()) })

	r.queue = amqp.Queue{Name: "q"}

	return r
}

type peerDrop int

const (
	// dropChannel closes the channel with a 406 and keeps the connection up.
	dropChannel peerDrop = iota
	// dropConnection closes the connection, and the socket once the client acknowledges.
	dropConnection
)

// amqpPeer speaks just enough AMQP 0-9-1 on loopback for the adapter to connect, open channels and
// consume. It answers the first drops consumes with consume-ok and then drops them, and leaves
// later ones alone. It counts what a broker would see: connections accepted and still open.
type amqpPeer struct {
	port  int
	drop  peerDrop
	drops int32

	accepted atomic.Int32
	open     atomic.Int32
	consumes atomic.Int32
}

func startAMQPPeer(t *testing.T, drop peerDrop, drops int32) *amqpPeer {
	t.Helper()

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	require.NoError(t, err)

	peer := &amqpPeer{port: ln.Addr().(*net.TCPAddr).Port, drop: drop, drops: drops}

	var (
		conns     []net.Conn
		accepting sync.WaitGroup
		serving   sync.WaitGroup
	)

	accepting.Add(1)

	go func() {
		defer accepting.Done()

		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}

			conns = append(conns, conn)

			peer.accepted.Add(1)
			peer.open.Add(1)
			serving.Add(1)

			go func() {
				defer serving.Done()
				defer peer.open.Add(-1)

				peer.serve(t, conn)
			}()
		}
	}()

	// Closes whatever the client left open, so no client goroutine outlives the test.
	t.Cleanup(func() {
		_ = ln.Close()

		accepting.Wait()

		for _, conn := range conns {
			_ = conn.Close()
		}

		serving.Wait()
	})

	return peer
}

// method is an AMQP method's class and method ids.
type method struct{ class, id uint16 }

// serve answers one client until either side closes the connection.
func (p *amqpPeer) serve(t *testing.T, conn net.Conn) {
	defer conn.Close()

	protocolHeader := make([]byte, 8)
	if _, err := io.ReadFull(conn, protocolHeader); err != nil {
		return
	}

	// connection.start: version 0-9, no server properties, PLAIN, en_US.
	send(conn, 0, method{10, 10}, []byte{0, 9}, u32(0), longstr("PLAIN"), longstr("en_US"))

	for {
		frameType, channel, payload, err := readFrame(conn)
		if err != nil {
			return
		}

		if frameType != 1 {
			continue // a heartbeat
		}

		switch m := (method{binary.BigEndian.Uint16(payload), binary.BigEndian.Uint16(payload[2:])}); m {
		case method{10, 11}: // connection.start-ok; tune with no channel limit and no heartbeat
			send(conn, 0, method{10, 30}, u16(0), u32(131072), u16(0))
		case method{10, 31}: // connection.tune-ok
		case method{10, 40}: // connection.open
			send(conn, 0, method{10, 41}, shortstr(""))
		case method{10, 50}: // connection.close
			send(conn, 0, method{10, 51})

			return
		case method{10, 51}: // connection.close-ok
			return
		case method{20, 10}: // channel.open
			send(conn, channel, method{20, 11}, longstr(""))
		case method{20, 40}: // channel.close
			send(conn, channel, method{20, 41})
		case method{20, 41}: // channel.close-ok
		case method{60, 10}: // basic.qos
			send(conn, channel, method{60, 11})
		case method{60, 20}: // basic.consume: reserved short, queue, consumer tag, ...
			_, rest := readShortstr(payload[6:])
			tag, _ := readShortstr(rest)
			n := p.consumes.Add(1)

			send(conn, channel, method{60, 21}, shortstr(tag))

			switch {
			case n > p.drops:
			case p.drop == dropChannel:
				send(conn, channel, method{20, 40}, u16(406), shortstr("PRECONDITION_FAILED"), u16(60), u16(20))
			case p.drop == dropConnection:
				send(conn, 0, method{10, 50}, u16(320), shortstr("CONNECTION_FORCED"), u16(0), u16(0))
			}
		default:
			t.Errorf("peer cannot answer method %d.%d", m.class, m.id)

			return
		}
	}
}

// send writes one method frame. A failed write means the client is gone, which the next read sees.
func send(w io.Writer, channel uint16, m method, args ...[]byte) {
	payload := binary.BigEndian.AppendUint16(nil, m.class)
	payload = binary.BigEndian.AppendUint16(payload, m.id)

	for _, arg := range args {
		payload = append(payload, arg...)
	}

	frame := binary.BigEndian.AppendUint16([]byte{1}, channel)
	frame = binary.BigEndian.AppendUint32(frame, uint32(len(payload)))
	frame = append(frame, payload...)
	frame = append(frame, 0xCE)

	_, _ = w.Write(frame)
}

// readFrame reads one frame and returns its type, channel and payload.
func readFrame(r io.Reader) (byte, uint16, []byte, error) {
	header := make([]byte, 7)
	if _, err := io.ReadFull(r, header); err != nil {
		return 0, 0, nil, err
	}

	// The payload, then the frame-end octet.
	rest := make([]byte, binary.BigEndian.Uint32(header[3:])+1)
	if _, err := io.ReadFull(r, rest); err != nil {
		return 0, 0, nil, err
	}

	return header[0], binary.BigEndian.Uint16(header[1:3]), rest[:len(rest)-1], nil
}

func readShortstr(b []byte) (string, []byte) {
	n := int(b[0])

	return string(b[1 : 1+n]), b[1+n:]
}

func u16(v uint16) []byte { return binary.BigEndian.AppendUint16(nil, v) }

func u32(v uint32) []byte { return binary.BigEndian.AppendUint32(nil, v) }

func shortstr(s string) []byte { return append([]byte{byte(len(s))}, s...) }

func longstr(s string) []byte { return append(u32(uint32(len(s))), s...) }
