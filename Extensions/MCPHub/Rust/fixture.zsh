# Synthetic upstream. Only accepts the fixed JSON shapes used in tests.
while IFS= read -r line; do
    [[ $line =~ '"id":([0-9]+)' ]] || continue
    seq=$match[1]
    case $line in
        *'"initialize"'*) result='{"protocolVersion":"2025-06-18","instructions":"Fixture","capabilities":{"tools":{},"prompts":{},"resources":{}}}' ;;
        *'"tools/list"'*) result='{"tools":[{"name":"echo","inputSchema":{"type":"object"}}]}' ;;
        *'"resources/list"'*) result='{"resources":[{"uri":"file:///sample"}]}' ;;
        *'"resources/templates/list"'*) result='{"resourceTemplates":[]}' ;;
        *'"prompts/list"'*) result='{"prompts":[]}' ;;
        *) [[ $line =~ '"value":"([a-zA-Z0-9]+)"' ]]
           result='{"text":"'$match[1]'","pid":'$$'}' ;;
    esac
    print -r -- '{"jsonrpc":"2.0","id":'$seq',"result":'$result'}'
done
