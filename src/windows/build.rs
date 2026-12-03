fn main() -> Result<(), Box<dyn std::error::Error>> {
    let schema = "../protocol/control.proto";
    println!("cargo:rerun-if-changed={schema}");
    prost_build::compile_fds(protox::compile([schema], ["../protocol"])?)?;
    Ok(())
}
