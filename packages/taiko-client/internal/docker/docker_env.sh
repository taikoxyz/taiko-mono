#!/bin/bash

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

L1_NODE_PORT=$(docker port l1_node | grep '0.0.0.0' | awk -F ':' '{print $2}')
export L1_HTTP=http://localhost:$L1_NODE_PORT
export L1_WS=ws://localhost:$L1_NODE_PORT

export L2_HTTP=http://localhost:$(docker port $L2_NODE | grep "0.0.0.0" | awk -F ':' 'NR==1 {print $2}')
L2_WS=ws://localhost:$(docker port $L2_NODE | grep "0.0.0.0" | awk -F ':' 'NR==2 {print $2}')
export L2_WS
export L2_AUTH=http://localhost:$(docker port $L2_NODE | grep "0.0.0.0" | awk -F ':' 'NR==3 {print $2}')
export JWT_SECRET=$DIR/nodes/jwt.hex

# wait until both chains are ready
for url in "$L1_WS" "$L2_WS"; do
    until cast chain-id --rpc-url "$url" 2> /dev/null; do sleep 1; done
done

echo "L1_HTTP: $L1_HTTP"
echo "L1_WS: $L1_WS"
echo "L2_HTTP: $L2_HTTP"
echo "L2_WS: $L2_WS"
echo "L2_AUTH: $L2_AUTH"
