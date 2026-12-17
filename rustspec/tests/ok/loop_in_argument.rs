fn add(a: i32, b: i32) -> i32 {
    a + b
}

fn main() {
    let r = add(
        {
            let mut s = 0;
            for i in 0..4 {
                s += i;
            }
            s
        },
        {
            let mut k = 1;
            while k < 100 {
                k *= 3;
            }
            k
        },
    );
    println!("{}", r);
}
