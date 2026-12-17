fn main() {
    let mut n: i64 = 0;
    while let _ = n {
        n += 1;
        if n > 2 {
            break;
        }
    }
    println!("{}", n);
}
