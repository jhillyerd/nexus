-- Hard delete one MCP server OAuth row by server name.
delete from mcp_server_oauth where mcp_server_name = $1
