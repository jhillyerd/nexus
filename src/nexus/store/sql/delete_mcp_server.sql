-- Hard delete one MCP server row by name.
delete from mcp_server where name = $1
