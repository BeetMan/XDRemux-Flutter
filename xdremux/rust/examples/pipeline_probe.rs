// Drive the public pipeline (plan or run) from the command line.
//
//   pipeline_probe run  <input.heic> <output.heic> '<config json>'
//   pipeline_probe plan <input.heic> '<config json>'
//
// Prints the pipeline JSON report verbatim.
fn main() {
    let args: Vec<String> = std::env::args().collect();
    let usage = "usage: pipeline_probe (run <in> <out> <cfg> | plan <in> <cfg>)";
    match args.get(1).map(String::as_str) {
        Some("run") if args.len() == 5 => {
            println!(
                "{}",
                xdremux_core::pipeline::run_pipeline(&args[2], &args[3], &args[4], 0)
            );
        }
        Some("plan") if args.len() == 4 => {
            println!(
                "{}",
                xdremux_core::pipeline::plan_output(&args[2], &args[3])
            );
        }
        _ => {
            eprintln!("{usage}");
            std::process::exit(2);
        }
    }
}
