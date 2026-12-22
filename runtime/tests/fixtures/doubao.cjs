const fs = require("node:fs");
const args = process.argv.slice(2);
const marker = "never-copy-this-marker";
if (process.env.CANARY || process.env.PACK_TOKEN || process.env.OPENAI_API_KEY) process.exit(10);
if (args.length === 1 && args[0] === "--help") {
  console.log("doubao login -C <dir> -p - --permission-mode ask_always --output-format json");
  process.exit(0);
}
const input = fs.readFileSync(0, "utf8");
const expected = ["-C", process.cwd(), "-p", "-", "--permission-mode", "ask_always", "--output-format", "json"];
if (JSON.stringify(args) !== JSON.stringify(expected) || fs.readdirSync(".").length ||
    (fs.statSync(".").mode & 0o077) || !input.includes('$(printf text)') ||
    /pk-mem-|never-copy-this-marker/.test(input)) process.exit(11);
if (process.env.HOME !== process.cwd() || process.env.TMPDIR !== process.cwd()) process.exit(12);
console.error(marker);
if (input.includes("overflow-test")) process.stdout.write("x".repeat(300000));
else if (input.includes("wait-test")) setTimeout(() => {}, 30000);
else if (input.includes("login-test")) {
  console.log(JSON.stringify({type:"result",subtype:"error_during_execution",
    is_error:true,errors:[marker],error:{code:"login_required"}}));
  process.exitCode = 1;
} else console.log(JSON.stringify({type:"result",subtype:"success",is_error:false,
    result:{type:"text",content:"春天来了。"},session_id:marker,log_id:marker,
    tool_calls:[],tool_calls_truncated:false,permission_denials:[]}));
