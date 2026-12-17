fn main() {
    let mut i = 0;
    while i < 3 {
        i += 1;
        let mut j = 0;
        loop {
            j += 1;
            if j > i {
                break;
            }
            println!("{}", i * 10 + j);
        }
    }
}
