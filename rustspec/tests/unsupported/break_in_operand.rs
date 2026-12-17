fn main() {
    let mut i = 0;
    loop {
        i += 1;
        let x = i + if i > 2 { break } else { 1 };
        println!("{}", x);
    }
}
