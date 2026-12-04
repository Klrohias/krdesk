fn main() -> Result<(), Box<dyn std::error::Error>> {
    let schema = "../protocol/control.proto";
    println!("cargo:rerun-if-changed={schema}");
    println!("cargo:rerun-if-changed=../protocol/service.proto");
    println!("cargo:rerun-if-changed=../protocol/desktop.proto");
    prost_build::compile_fds(protox::compile([schema], ["../protocol"])?)?;
    Ok(())
}
