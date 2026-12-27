package rabbitmq

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/google/uuid"
	amqp "github.com/rabbitmq/amqp091-go"
	"github.com/taikoxyz/taiko-mono/packages/relayer"
	"github.com/taikoxyz/taiko-mono/packages/relayer/pkg/queue"
)

type RabbitMQ struct {
	conn              *amqp.Connection
	ch                *amqp.Channel
	queue             amqp.Queue
	unprofitableQueue amqp.Queue
	transientQueue    amqp.Queue
	opts              queue.NewQueueOpts

	connErrCh chan *amqp.Error

	chErrCh chan *amqp.Error

	notifyReturnCh chan amqp.Return

	subscriptionCtx    context.Context
	subscriptionCancel context.CancelFunc
}

func NewQueue(opts queue.NewQueueOpts) (*RabbitMQ, error) {
	slog.Info("dialing rabbitmq connection")

	r := &RabbitMQ{
		opts: opts,
	}

	err := r.connect()
	if err != nil {
		return nil, err
	}

	return r, nil
}

func (r *RabbitMQ) connect() error {
	slog.Info("connecting to rabbitmq")

	if r.subscriptionCancel != nil {
		r.subscriptionCancel()
	}

	conn, err := amqp.DialConfig(
		fmt.Sprintf(
			"amqp://%v:%v@%v:%v/",
			r.opts.Username,
			r.opts.Password,
			r.opts.Host,
			r.opts.Port,
		), amqp.Config{
			Heartbeat: 10 * time.Second,
		})
	if err != nil {
		relayer.QueueConnectionInstantiatedErrors.Inc()

		return err
	}

	ch, err := conn.Channel()
	if err != nil {
		relayer.QueueConnectionInstantiatedErrors.Inc()

		return err
	}

	if err := ch.Qos(int(r.opts.PrefetchCount), 0, false); err != nil {
		relayer.QueueConnectionInstantiatedErrors.Inc()

		return err
	}

	r.conn = conn
	r.ch = ch

	r.connErrCh = r.conn.NotifyClose(make(chan *amqp.Error))

	r.chErrCh = r.ch.NotifyClose(make(chan *amqp.Error))

	r.subscriptionCtx, r.subscriptionCancel = context.WithCancel(context.Background())

	slog.Info("connected to rabbitmq")

	relayer.QueueConnectionInstantiated.Inc()

	return nil
}

func (r *RabbitMQ) Start(ctx context.Context, queueName string) error {
	dlxQueue := fmt.Sprintf("dlx-%v", queueName)

	exchange := "messages"

	dlxExchange := "messages-dlx"

	routingKey := fmt.Sprintf("%v-process", queueName)

	routingKeyUnprofitable := fmt.Sprintf("%v-unprofitable", queueName)

	routingKeyTransient := fmt.Sprintf("%v-transient", queueName)

	slog.Info("declaring rabbitmq dlx exchange", "exchange", dlxExchange)

	// declare the dead letter exchange for when a message is negatively acknowledged
	// with no requeue
	if err := r.ch.ExchangeDeclare(
		dlxExchange,
		"direct",
		true,
		false,
		false,
		false,
		nil,
	); err != nil {
		return err
	}

	slog.Info("declaring rabbitmq exchange", "exchange", exchange)

	if err := r.ch.ExchangeDeclare(
		exchange,
		"direct",
		true,
		false,
		false,
		false,
		nil,
	); err != nil {
		return err
	}

	slog.Info("declaring rabbitmq dlx queue", "queue", dlxQueue)

	// declare the queue on the dead letter exchange they should be routed to
	if _, err := r.ch.QueueDeclare(
		dlxQueue,
		true,
		false,
		false,
		false,
		map[string]interface{}{
			"x-dead-letter-exchange":    exchange,
			"x-dead-letter-routing-key": routingKey,
		},
	); err != nil {
		return err
	}

	slog.Info("binding dlx exchange and dlx exchange")

	if err := r.ch.QueueBind(dlxQueue, routingKey, dlxExchange, false, nil); err != nil {
		return err
	}

	slog.Info("declaring rabbitmq queue", "queue", queueName)

	q, err := r.declareProcessingQueue(queueName, dlxExchange, routingKey)
	if err != nil {
		return err
	}

	slog.Info("binding queue and exchange", "queue", queueName, "exchange", exchange)

	if err := r.ch.QueueBind(queueName, routingKey, exchange, false, nil); err != nil {
		return err
	}

	// we declare a queue where unprofitable messages go, which no
	// consumer listens on. We add an expiration to them, and a dead-letter exchange
	// of the original exchange and queue for processing messages, so once
	// they are expired, they will be picked up again to check in the normal
	// processing flow.
	unprofitableArgs := amqp.Table{}

	// we set the routing key to be the process message routing key, not the unprofitable
	// message routing key.
	unprofitableArgs["x-dead-letter-exchange"] = exchange
	unprofitableArgs["x-dead-letter-routing-key"] = routingKey

	unprofitableQueueName := fmt.Sprintf("%v-unprofitable", queueName)

	unprofitableQueue, err := r.ch.QueueDeclare(
		unprofitableQueueName,
		true,
		false,
		false,
		false,
		unprofitableArgs,
	)
	if err != nil {
		return err
	}

	slog.Info("binding queue and exchange", "queue", unprofitableQueueName, "exchange", exchange)

	if err := r.ch.QueueBind(unprofitableQueueName, routingKeyUnprofitable, exchange, false, nil); err != nil {
		return err
	}

	// A message whose processing failed for a transient reason waits here rather than going
	// straight back to the head of the main queue. The consumer prefetches one message at a time
	// and acknowledges only after processing, so an immediate requeue hands the replica the same
	// message forever: one that can never resolve — a MessageSent whose source transaction was
	// reorged out, say — stops the replica relaying anything at all. Parking it here for the
	// expiration instead frees the slot, and the dead-letter route below returns it afterwards, so
	// a claim is delayed rather than dropped.
	transientArgs := amqp.Table{}

	transientArgs["x-dead-letter-exchange"] = exchange
	transientArgs["x-dead-letter-routing-key"] = routingKey

	transientQueueName := fmt.Sprintf("%v-transient", queueName)

	transientQueue, err := r.ch.QueueDeclare(
		transientQueueName,
		true,
		false,
		false,
		false,
		transientArgs,
	)
	if err != nil {
		return err
	}

	slog.Info("binding queue and exchange", "queue", transientQueueName, "exchange", exchange)

	if err := r.ch.QueueBind(transientQueueName, routingKeyTransient, exchange, false, nil); err != nil {
		return err
	}

	r.queue = q

	r.unprofitableQueue = unprofitableQueue

	r.transientQueue = transientQueue

	return nil
}

// declareProcessingQueue declares the main queue with the dead-letter routing key this release
// wants, and settles for the arguments an existing queue already carries when it cannot.
//
// Without x-dead-letter-routing-key a dead-lettered message keeps the routing key it was published
// with — the queue's own name, since the indexer publishes through the default exchange — while
// dlx-<queue> is bound with the -process key. A direct exchange discards what it cannot route, so a
// message rejected with no requeue was destroyed rather than parked, and the permanently empty
// dead-letter queue looked like evidence that none had been.
//
// A durable queue's arguments are fixed once it exists: declaring it with a different set is
// answered with 406 PRECONDITION_FAILED and the channel is closed. Every deployment that predates
// this release has such a queue, and both the processor and the indexer declare it, so insisting
// would stop the whole relayer on rollout — trading a silent loss for a certain outage, and one
// whose only in-band repair (deleting the queue) destroys the claims still sitting in it.
//
// So the argument is offered, not required. A queue that accepts it is correct from that moment; a
// queue that refuses keeps the behaviour it has always had, and the operator is told plainly what is
// still wrong and how to fix it. Fixing it is a deliberate act with a live queue in hand, which is
// the only safe way round.
func (r *RabbitMQ) declareProcessingQueue(queueName, dlxExchange, routingKey string) (amqp.Queue, error) {
	q, err := r.ch.QueueDeclare(queueName, true, false, false, false, amqp.Table{
		"x-dead-letter-exchange":    dlxExchange,
		"x-dead-letter-routing-key": routingKey,
	})
	if err == nil {
		return q, nil
	}

	var amqpErr *amqp.Error
	if !errors.As(err, &amqpErr) || amqpErr.Code != amqp.PreconditionFailed {
		return amqp.Queue{}, err
	}

	// The broker closed the channel under us when it refused; everything after this needs a live
	// one. The connection itself survives a channel-level exception.
	if err := r.reopenChannel(); err != nil {
		return amqp.Queue{}, fmt.Errorf("reopening channel after %q was refused: %w", queueName, err)
	}

	q, declareErr := r.ch.QueueDeclare(queueName, true, false, false, false, amqp.Table{
		"x-dead-letter-exchange": dlxExchange,
	})
	if declareErr != nil {
		return amqp.Queue{}, describeRedeclareFailure(queueName, declareErr)
	}

	slog.Error("queue predates the dead-letter routing key and keeps its own arguments",
		"queue", queueName,
		"refusedWith", err.Error(),
		"consequence", "a message rejected for good is discarded by the broker instead of being "+
			"kept on dlx-"+queueName,
		"remedy", "set dead-letter-routing-key to "+routingKey+" with a broker policy on this "+
			"queue, which needs no redeclare and can be applied while it is running; or drain it "+
			"and delete it so the next start declares it afresh",
	)

	return q, nil
}

// reopenChannel replaces the channel after the broker closed it, keeping the connection.
func (r *RabbitMQ) reopenChannel() error {
	ch, err := r.conn.Channel()
	if err != nil {
		return err
	}

	if err := ch.Qos(int(r.opts.PrefetchCount), 0, false); err != nil {
		return err
	}

	r.ch = ch
	r.chErrCh = r.ch.NotifyClose(make(chan *amqp.Error))

	return nil
}

// reopen replaces a closed channel, and dials a new connection only when the old one is closed too.
// RabbitMQ can close a channel and keep the connection, and connect would replace r.conn without
// closing it, which leaves the old socket and its heartbeat running.
func (r *RabbitMQ) reopen() error {
	if r.conn != nil && !r.conn.IsClosed() {
		return r.reopenChannel()
	}

	return r.connect()
}

// describeRedeclareFailure turns the broker's refusal to redeclare a queue into something an
// operator can act on.
//
// A durable queue's arguments are fixed once it exists: redeclaring it with a different set is
// answered with 406 PRECONDITION_FAILED and the channel is closed. Adding x-dead-letter-routing-key
// to the main queue therefore stops a relayer whose queue predates it from starting, and the raw
// error says only that the arguments are not equivalent — not which queue, or what to do.
//
// There is no in-place fix: an existing queue has to be drained and deleted so the next start
// declares it afresh, or the argument applied through a broker policy instead. Both are operator
// decisions, so this explains rather than guesses.
func describeRedeclareFailure(queueName string, err error) error {
	var amqpErr *amqp.Error
	if !errors.As(err, &amqpErr) || amqpErr.Code != amqp.PreconditionFailed {
		return err
	}

	return fmt.Errorf(
		"queue %q already exists with different arguments (%w). This release adds "+
			"x-dead-letter-routing-key to it, without which a message rejected for good is "+
			"discarded by the broker rather than kept on dlx-%s. A durable queue's arguments "+
			"cannot be changed in place: drain and delete %q so it is declared afresh, or set the "+
			"argument through a broker policy",
		queueName, err, queueName, queueName,
	)
}

func (r *RabbitMQ) Close(ctx context.Context) {
	if err := r.ch.Close(); err != nil {
		if err != amqp.ErrClosed {
			slog.Info("error closing rabbitmq connection", "err", err.Error())
		}
	}

	slog.Info("closed rabbitmq channel")

	if err := r.conn.Close(); err != nil {
		if err != amqp.ErrClosed {
			slog.Info("error closing rabbitmq connection", "err", err.Error())
		}
	}

	slog.Info("closed rabbitmq connection")
}

func (r *RabbitMQ) Publish(
	ctx context.Context,
	queueName string,
	msg []byte,
	headers map[string]interface{},
	expiration *string,
) error {
	slog.Info("publishing rabbitmq msg to queue", "queue", r.queue.Name)

	p := amqp.Publishing{
		ContentType:  "text/plain",
		Body:         msg,
		MessageId:    uuid.New().String(),
		DeliveryMode: 2, // persistent messages, saved to disk to survive server restart
		Headers:      headers,
	}

	if expiration != nil {
		p.Expiration = *expiration
	}

	err := r.ch.PublishWithContext(ctx,
		"",
		queueName,
		true,
		false,
		p,
	)
	if err != nil {
		relayer.QueueMessagePublishedErrors.Inc()

		if err == amqp.ErrClosed {
			slog.Error("amqp channel closed", "err", err.Error())

			err := r.reopen()
			if err != nil {
				return err
			}

			return r.Publish(ctx, queueName, msg, headers, expiration)
		} else {
			return err
		}
	}

	relayer.QueueMessagePublished.Inc()

	return nil
}

func (r *RabbitMQ) Ack(ctx context.Context, msg queue.Message) error {
	rmqMsg := msg.Internal.(amqp.Delivery)

	err := rmqMsg.Ack(false)

	if err != nil {
		slog.Error("error acknowledging rabbitmq message", "err", err.Error())
		return err
	}

	slog.Info("acknowledged rabbitmq message", "msgId", rmqMsg.MessageId)

	relayer.QueueMessageAcknowledged.Inc()

	return nil
}

func (r *RabbitMQ) Nack(ctx context.Context, msg queue.Message, requeue bool) error {
	rmqMsg := msg.Internal.(amqp.Delivery)

	err := rmqMsg.Nack(false, requeue)
	if err != nil {
		slog.Error("error negatively acknowledging rabbitmq message", "err", err.Error())
		return err
	}

	slog.Info("negatively acknowledged rabbitmq message", "msgId", rmqMsg.MessageId, "requeue", requeue)

	relayer.QueueMessageNegativelyAcknowledged.Inc()

	return nil
}

// Notify should be called by publishers who wish to be notified of subscription errors.
func (r *RabbitMQ) Notify(ctx context.Context, wg *sync.WaitGroup) error {
	wg.Add(1)

	defer func() {
		wg.Done()
	}()

	slog.Info("rabbitmq notify running")

	for {
		select {
		case <-ctx.Done():
			slog.Info("rabbitmq context closed")

			return nil
		case err := <-r.connErrCh:
			logNotifyClose("rabbitmq notify close connection", err)

			relayer.QueueConnectionNotifyClosed.Inc()

			r.Close(ctx)

			if err := r.connect(); err != nil {
				slog.Error("error reconnecting to rabbitmq after notify closed", "err", err.Error())
				return err
			}

			return queue.ErrClosed
		case err := <-r.chErrCh:
			logNotifyClose("rabbitmq notify close channel", err)

			relayer.QueueChannelNotifyClosed.Inc()

			r.Close(ctx)

			if err := r.connect(); err != nil {
				slog.Error("error reconnecting to rabbitmq after notify closed", "err", err.Error())
				return err
			}

			return queue.ErrClosed
		case returnMsg := <-r.notifyReturnCh:
			slog.Error("rabbitmq notify return", "id", returnMsg.MessageId, "err", returnMsg.ReplyText)
			slog.Info("rabbitmq attempting republish of returned msg", "id", returnMsg.MessageId)

			if err := r.Publish(ctx, r.queue.Name, returnMsg.Body, returnMsg.Headers, &returnMsg.Expiration); err != nil {
				slog.Error("error publishing msg", "err", err.Error())
			}
		}
	}
}

// logNotifyClose records a close notification, which carries no error when the close was graceful.
func logNotifyClose(message string, err *amqp.Error) {
	if err != nil {
		slog.Error(message, "err", err.Error())

		return
	}

	slog.Error(message)
}

// Subscribe should be called by consumers.
func (r *RabbitMQ) Subscribe(ctx context.Context, msgChan chan<- queue.Message, wg *sync.WaitGroup) error {
	wg.Add(1)

	defer func() {
		wg.Done()
	}()

	slog.Info("subscribing to rabbitmq messages", "queue", r.queue.Name)

	msgs, err := r.ch.Consume(
		r.queue.Name,
		"",
		false, // disable auto-acknowledge until after processing
		false,
		false,
		false,
		nil,
	)

	if err != nil {
		if err == amqp.ErrClosed {
			slog.Info("can't subscribe to rabbitmq, channel closed. attempting reconnection")

			if err := r.reopen(); err != nil {
				slog.Error("error reconnecting to channel during subscribe", "err", err.Error())
				return err
			}

			msgs, err = r.ch.Consume(
				r.queue.Name,
				"",
				false, // disable auto-acknowledge until after processing
				false,
				false,
				false,
				nil,
			)
			if err != nil {
				return err
			}
		} else {
			return err
		}
	}

	for {
		select {
		case <-r.subscriptionCtx.Done():
			defer r.Close(ctx)

			slog.Info("rabbitmq subscription ctx cancelled")

			return queue.ErrClosed
		case <-ctx.Done():
			defer r.Close(ctx)

			slog.Info("rabbitmq context cancelled")

			return nil
		case err := <-r.connErrCh:
			// A graceful close closes the notify channel without sending, so a receive yields a
			// nil *amqp.Error — and Error() has a value receiver, so calling it through that nil
			// pointer panics the consume loop. Notify already guards both arms; this one did not.
			logNotifyClose("rabbitmq notify close connection", err)

			return queue.ErrClosed
		case err := <-r.chErrCh:
			logNotifyClose("rabbitmq notify close channel", err)

			return queue.ErrClosed
		case d, ok := <-msgs:
			if !ok {
				slog.Error("rabbitmq msg channel was closed")
				return queue.ErrClosed
			}

			if d.Body != nil {
				slog.Info("rabbitmq message found", "msgId", d.MessageId)

				stopped, err := r.forwardDelivery(ctx, msgChan, d)
				if !stopped {
					continue
				}

				// Torn down with a delivery in hand, which stays unacknowledged. Closing the
				// connection is what hands it back to the broker, and it is the same thing the
				// two arms of the select below do.
				defer r.Close(ctx)

				slog.Info("rabbitmq subscription ended while forwarding a message", "msgId", d.MessageId)

				return err
			} else {
				slog.Info("nil body message, queue is closed")
				return queue.ErrClosed
			}
		}
	}
}

// forwardDelivery hands a delivery to the consumer, and abandons it when the subscription is being
// torn down instead of waiting for a receiver that will never come.
//
// The consumer is the processor's event loop, reading an unbuffered channel, and it returns as soon
// as its context is cancelled. That cancellation does not wake a send already parked on the
// channel: the loop selects between the two, and picks uniformly at random when both are ready, so
// it can leave with a delivery still waiting to be handed over. Nothing reads the channel after
// that, so the send never completes, Subscribe never returns, and the wg.Done it defers never runs
// — Processor.Close waits on that WaitGroup, so a SIGTERM becomes a SIGKILL.
//
// It reports whether the caller should stop, and with which error. A cancelled processor context is
// the graceful stop the select in Subscribe returns nil for, and a cancelled subscription context
// is the ErrClosed it returns there, which is what makes the backoff retry resubscribe.
func (r *RabbitMQ) forwardDelivery(
	ctx context.Context,
	msgChan chan<- queue.Message,
	d amqp.Delivery,
) (bool, error) {
	select {
	case msgChan <- queue.Message{
		Body:        d.Body,
		Internal:    d,
		Redelivered: d.Redelivered,
	}:
		return false, nil
	case <-ctx.Done():
		return true, nil
	case <-r.subscriptionCtx.Done():
		return true, queue.ErrClosed
	}
}
