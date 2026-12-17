fn main() {
    let x = 2;
    let y = match x {
        1 => 10,
        _ => 20,
    };
    println!("{}", y);
}
